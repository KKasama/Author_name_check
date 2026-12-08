"""
研究者の名寄せ結果を確認するスクリプト（OpenAlex × Python）— name_check.R の Python 版

- 候補プロフィールから期間内の論文を取得し、論文に印刷された著者名（raw_author_name）と
  所属機関（ROR）で「本人」「別人（除外）」「要確認」を判定
    本人      ：姓と名が一致 かつ 所属が大阪大学（ROR一致）
    別人（除外）：姓が一致しない
    要確認    ：姓は一致するが、名または所属が一致しない／確認できない（人の目で確認）
    対象外    ：論文ではない種類の記録（既定は peer-review＝査読への著者回答など）
  補助の根拠（detail の列）：orcid_match（著者欄の ORCID）、subfield_match（分野）
    ORCID が本人のものと違う場合は「要確認」。分野の不一致は参考表示（要確認の理由に追記）。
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

# 所属の判定に使う ROR（大阪大学：ror.org/035t8zc32、OpenAlex ID I98285908）。
# 機関の系列（lineage）に大阪大学が入っていれば、附属病院・研究所などの下位組織も一致とみなす。
OK_ROR = {"035t8zc32"}
OK_OPENALEX_INST = {"I98285908"}

# 集計の対象外にする論文の種類（OpenAlex の type）。空にすると全種類を集計する。
# 例：査読への著者回答（Publons）は論文ではないので、既定で対象外にする。
EXCLUDE_TYPES = {"peer-review"}

# 分野（subfield）の基準：「本人」と判定した論文のうち、この本数以上ある分野を、その研究者の主な分野とみなす
SUBFIELD_MIN = 2

# 名寄せの候補（プロフィールID）と、論文上の名前のパターン
#   name   : 姓（英字と漢字の表記ゆれ）
#   given  : 名（英字と漢字）
#   initial: 名のイニシャル（"H." や "H" だけの表記を名の一致とみなす）
#   orcids : 本人の ORCID（論文の著者欄の ORCID との照合に使う）
RESEARCHERS = {
    "Eguchi": {"ids": ["A5073472318", "A5103169151", "A5126971294", "A5160652577",
                       "A5146829690", "A5137221540", "A5037889237"],
               "name": r"Eguchi|江口", "given": r"Hidetoshi|英利", "initial": "H",
               "orcids": {"0000-0002-2318-1129"}},   # 2つ目の候補の 0000-0002-3232-6318 は同一人物か要確認
    "Ikebe":  {"ids": ["A5030387640"],
               "name": r"Ikebe|池邉|池邊|池辺", "given": r"Kazunori|一典", "initial": "K",
               "orcids": {"0000-0001-5696-6785"}},
    "Nakano": {"ids": ["A5033485690", "A5085320533", "A5131482474",
                       "A5145539073", "A5041082056"],
               "name": r"Nakano|中野", "given": r"Takayoshi|貴由", "initial": "T",
               "orcids": {"0000-0001-8052-1698"}},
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
              "select": "id,publication_year,type,primary_topic,authorships"}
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


def given_name_ok(printed, r):
    """姓を取り除いた残りに、名（またはそのイニシャル）が含まれるか"""
    rest = re.sub(r["name"], " ", printed, flags=re.IGNORECASE)
    if re.search(r["given"], rest, re.IGNORECASE):
        return True
    tokens = [t for t in re.split(r"[^A-Za-z]+", rest) if t]
    return r["initial"].lower() in [t.lower() for t in tokens if len(t) == 1]


def affiliation_status(authorship):
    """所属の判定：('ok' | 'other' | 'none', 論文上の所属機関名)"""
    insts = authorship.get("institutions") or []
    names = "; ".join(i.get("display_name") or "" for i in insts)
    if not insts:
        return "none", names
    for i in insts:
        if short(i.get("ror")) in OK_ROR:
            return "ok", names
        if any(short(x) in OK_OPENALEX_INST for x in (i.get("lineage") or []) + [i.get("id")]):
            return "ok", names
    return "other", names


def judge(work, r):
    """1本の論文について、候補プロフィールに紐付いた著者の判定行を返す"""
    authorships = work.get("authorships", [])
    wtype = work.get("type")
    topic = work.get("primary_topic") or {}
    info = {"work_type": wtype, "n_authors": len(authorships),  # 100以上は途中まで（切れている場合あり）
            "field": (topic.get("field") or {}).get("display_name"),
            "subfield": (topic.get("subfield") or {}).get("display_name")}
    hits = [a for a in authorships
            if short((a.get("author") or {}).get("id")) in r["ids"]]
    if not hits:
        return [{"profile_id": None, "printed_name": None, "affiliation": None,
                 "surname_match": None, "status": "要確認",
                 "reason": "著者一覧が途中で切れている", **info}]
    rows = []
    for a in hits:
        nm = a.get("raw_author_name")
        aff, aff_names = affiliation_status(a)
        raw_orcid = short(a.get("raw_orcid"))
        orcid_match = ("なし" if not raw_orcid
                       else "一致" if raw_orcid in r["orcids"] else "不一致")
        row = {"profile_id": short(a["author"]["id"]), "printed_name": nm,
               "affiliation": aff_names, "orcid_match": orcid_match, **info}
        if wtype in EXCLUDE_TYPES:
            row.update(surname_match=bool(nm and re.search(r["name"], nm, re.IGNORECASE)),
                       status="対象外", reason=f"論文以外の種類（{wtype}）")
        elif not nm or not re.search(r["name"], nm, re.IGNORECASE):
            row.update(surname_match=False, status="別人（除外）", reason="姓が不一致")
        else:
            given = given_name_ok(nm, r)
            reasons = []
            if not given:
                reasons.append("名が不一致または不明")
            if aff == "none":
                reasons.append("所属情報なし")
            elif aff == "other":
                reasons.append("所属がROR不一致")
            if orcid_match == "不一致":
                reasons.append(f"ORCIDが本人と異なる（{raw_orcid}）")
            row.update(surname_match=True,
                       status="本人" if not reasons else "要確認",
                       reason="; ".join(reasons))
        rows.append(row)
    return rows


def main():
    if not API_KEY:
        sys.exit('APIキーが未設定です。export OPENALEX_API_KEY="..." を実行してください。')
    os.makedirs(OUT, exist_ok=True)

    rows = []
    for who, r in RESEARCHERS.items():
        print("取得中:", who)
        for w in fetch_works(r["ids"]):
            res = judge(w, r)
            if res[0]["profile_id"] is None:
                # 1件ずつ取り直すと著者一覧が最後まで返る
                full = get(f"{API}/works/{short(w['id'])}")
                res = judge(full, r)
            for x in res:
                rows.append({"researcher": who, "work_id": w["id"],
                             "year": w["publication_year"], **x})
    detail = pd.DataFrame(rows)

    # 分野（subfield）の照合：「本人」の論文で SUBFIELD_MIN 本以上ある分野を、その研究者の主な分野とする
    cnt = (detail[detail["status"] == "本人"].dropna(subset=["subfield"])
           .groupby(["researcher", "subfield"])["work_id"].nunique())
    main_fields = {who: set(c[c >= SUBFIELD_MIN].index.get_level_values("subfield"))
                   for who, c in cnt.groupby(level="researcher")}

    def subfield_match(row):
        if not isinstance(row["subfield"], str):
            return "不明"
        return "一致" if row["subfield"] in main_fields.get(row["researcher"], set()) else "不一致"

    detail["subfield_match"] = detail.apply(subfield_match, axis=1)
    mask = (detail["status"] == "要確認") & (detail["subfield_match"] == "不一致")
    detail.loc[mask, "reason"] = (detail.loc[mask, "reason"].fillna("")
                                  .map(lambda x: x + "; " if x else "") + "分野が主な分野と異なる")

    # プロフィールの表示名・ORCID
    all_ids = [i for r in RESEARCHERS.values() for i in r["ids"]]
    meta = pd.DataFrame([
        {"profile_id": short(a["id"]), "display_name": a["display_name"],
         "orcid": short(a.get("orcid")), "全期間の論文数": a["works_count"]}
        for a in get(f"{API}/authors", {"filter": "id:" + "|".join(all_ids),
                                        "per_page": 100})["results"]])

    def uniq(df, status):
        return df.loc[df["status"] == status, "work_id"].nunique()

    # 論文ごとの最終判定（本人 ＞ 要確認 ＞ 別人）。同じ論文が複数プロフィールに出ても1本として数える
    rank = {"本人": 0, "要確認": 1, "別人（除外）": 2, "対象外": 3}
    work_status = (detail.assign(_r=detail["status"].map(rank))
                   .sort_values("_r").drop_duplicates(["researcher", "work_id"]))

    # 表1：プロフィールごと
    t1 = []
    for (who, pid), g in detail.dropna(subset=["profile_id"]).groupby(["researcher", "profile_id"]):
        ex = g.loc[g["status"] == "別人（除外）", "printed_name"].value_counts().head(5)
        t1.append({"researcher": who, "profile_id": pid,
                   "期間内の論文": g["work_id"].nunique(),
                   "本人": uniq(g, "本人"), "要確認": uniq(g, "要確認"),
                   "別人除外": uniq(g, "別人（除外）"), "対象外": uniq(g, "対象外"),
                   "除外した論文上の名前": "; ".join(ex.index),
                   "主なサブフィールド（上位3）": "; ".join(
                       f"{k}({v})" for k, v in g.loc[g["status"] == "本人"]
                       .drop_duplicates("work_id")["subfield"].value_counts().head(3).items())})
    t1 = pd.DataFrame(t1).merge(meta, on="profile_id", how="left")

    # 表2：研究者ごと（論文ごとの最終判定で数えるので、3つの合計が取得した論文数になる）
    t2 = pd.DataFrame([{
        "researcher": who,
        "候補プロフィール数": detail.loc[detail["researcher"] == who, "profile_id"].nunique(),
        "確認済みの論文": int((g["status"] == "本人").sum()),
        "要確認": int((g["status"] == "要確認").sum()),
        "別人として除外": int((g["status"] == "別人（除外）").sum()),
        "論文以外（対象外）": int((g["status"] == "対象外").sum()),
        "分野が主な分野と異なる（本人）": int(((g["status"] == "本人") & (g["subfield_match"] == "不一致")).sum()),
        "分野が主な分野と異なる（要確認）": int(((g["status"] == "要確認") & (g["subfield_match"] == "不一致")).sum()),
        "参考：姓一致のみ（従来基準）": detail.loc[(detail["researcher"] == who) &
                                         (detail["surname_match"] == True), "work_id"].nunique()}
        for who, g in work_status.groupby("researcher")])

    # 表3：確認済み論文数の推移
    t3 = (work_status[work_status["status"] == "本人"]
          .pivot_table(index="researcher", columns="year", values="work_id",
                       aggfunc="count", fill_value=0))

    # 表4：研究者ごとの主な分野（「本人」の論文のサブフィールド別の本数）
    ok = work_status[(work_status["status"] == "本人")].dropna(subset=["subfield"])
    t4 = (ok.groupby(["researcher", "field", "subfield"]).size().rename("本数").reset_index()
          .sort_values(["researcher", "本数"], ascending=[True, False]))
    t4["割合(%)"] = (t4["本数"] / t4.groupby("researcher")["本数"].transform("sum") * 100).round(1)
    t4["主な分野"] = t4["本数"].map(lambda n: "○" if n >= SUBFIELD_MIN else "")
    t4 = t4.groupby("researcher").head(10)

    pd.set_option("display.width", 200, "display.max_columns", None)
    print("\n===== 表1：プロフィールごとの名寄せ結果 =====\n", t1.to_string(index=False))
    print("\n===== 表2：研究者ごとのまとめ =====\n", t2.to_string(index=False))
    print("\n===== 表3：確認済み論文数の推移 =====\n", t3.to_string())
    print("\n===== 表4：研究者ごとの主な分野（上位10） =====\n", t4.to_string(index=False))

    for name, df, idx in [("name_check_profiles.csv", t1, False), ("name_check_summary.csv", t2, False),
                          ("name_check_by_year.csv", t3, True), ("name_check_detail.csv", detail, False),
                          ("name_check_subfields.csv", t4, False)]:
        df.to_csv(os.path.join(OUT, name), index=idx, encoding="utf-8-sig")
    print("\n結果を保存しました:", OUT)


if __name__ == "__main__":
    main()
