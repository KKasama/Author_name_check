# ============================================================
# 研究者の名寄せ結果を確認するスクリプト（OpenAlex × openalexR）
#   - 論文1本ごとに、論文上の名前（姓・名）と所属（ROR）で判定
#       本人      ：姓と名が一致 かつ 所属が大阪大学（ROR 035t8zc32、系列を含む）
#       別人（除外）：姓が一致しない
#       要確認    ：姓は一致するが、名または所属が一致しない・確認できない（reason列に理由）
#       対象外    ：論文ではない種類の記録（既定は peer-review＝査読への著者回答など）
#   補助の根拠（detail の列）：orcid_match（著者欄の ORCID）、subfield_match（分野）
#       ORCID が本人のものと違う場合は「要確認」。分野の不一致は参考表示（要確認の理由に追記）。
#   - 別人と判定した論文が、論文上でどの名前だったかも表示
#   - 著者一覧が切れた論文は1件ずつ取り直して再判定
#   - 確認済みの論文数を研究者×年で集計
# 使い方：RStudio で File > Open File… から開き、全体を選択して command + Enter
# ============================================================

library(openalexR)
library(dplyr)

FROM <- "2024-01-01"
TO   <- "2026-12-31"
OUT  <- "/Volumes/HDD2/openalex_analysis"   # 結果の保存先（他の環境では "output" などに変更）
dir.create(OUT, showWarnings = FALSE, recursive = TRUE)

# 所属の判定に使う ROR（大阪大学：ror.org/035t8zc32、OpenAlex ID I98285908）。
# 機関の系列（lineage）に大阪大学が入っていれば、附属病院・研究所などの下位組織も一致とみなす。
OK_ROR           <- c("035t8zc32")
OK_OPENALEX_INST <- c("I98285908")

# 集計の対象外にする論文の種類（OpenAlex の type）。character(0) にすると全種類を集計する。
# 例：査読への著者回答（Publons）は論文ではないので、既定で対象外にする。
EXCLUDE_TYPES <- c("peer-review")

# 分野（subfield）の基準：「本人」と判定した論文のうち、この本数以上ある分野を、その研究者の主な分野とみなす
SUBFIELD_MIN <- 2

# ---- 名寄せの候補（プロフィールID）と、論文上の名前のパターン ----
#   name   : 姓（英字と漢字の表記ゆれ）
#   given  : 名（英字と漢字）
#   initial: 名のイニシャル（"H." や "H" だけの表記を名の一致とみなす）
#   orcids : 本人の ORCID（論文の著者欄の ORCID との照合に使う）
researchers <- list(
  Eguchi = list(ids = c("A5073472318", "A5103169151", "A5126971294", "A5160652577",
                        "A5146829690", "A5137221540", "A5037889237"),
                name = "Eguchi|江口", given = "Hidetoshi|英利", initial = "H",
                orcids = c("0000-0002-2318-1129")),   # 2つ目の候補の 0000-0002-3232-6318 は同一人物か要確認
  Ikebe  = list(ids = c("A5030387640"),
                name = "Ikebe|池邉|池邊|池辺", given = "Kazunori|一典", initial = "K",
                orcids = c("0000-0001-5696-6785")),
  Nakano = list(ids = c("A5033485690", "A5085320533", "A5131482474",
                        "A5145539073", "A5041082056"),
                name = "Nakano|中野", given = "Takayoshi|貴由", initial = "T",
                orcids = c("0000-0001-8052-1698"))
)

# ---- 判定に使う小さな関数 ----
short <- function(x) if (length(x) == 0 || is.na(x[1])) "" else sub(".*/", "", as.character(x[1]))

# 姓を取り除いた残りに、名（またはそのイニシャル）が含まれるか
given_name_ok <- function(printed, r) {
  rest <- gsub(r$name, " ", printed, ignore.case = TRUE)
  if (grepl(r$given, rest, ignore.case = TRUE)) return(TRUE)
  tokens <- strsplit(rest, "[^A-Za-z]+")[[1]]
  tokens <- tokens[nchar(tokens) > 0]
  tolower(r$initial) %in% tolower(tokens[nchar(tokens) == 1])
}

# 所属の判定："ok"（大阪大学系）/ "other"（他機関）/ "none"（所属情報なし）
affiliation_status <- function(a) {
  insts <- a$institutions
  if (is.null(insts) || length(insts) == 0) return(list(status = "none", names = ""))
  nms <- paste(vapply(insts, function(i) if (is.null(i$display_name)) "" else i$display_name,
                      character(1)), collapse = "; ")
  ok <- any(vapply(insts, function(i) {
    ids <- c(unlist(i$lineage), i$id)
    short(i$ror) %in% OK_ROR ||
      any(vapply(as.list(ids), short, character(1)) %in% OK_OPENALEX_INST)
  }, logical(1)))
  list(status = if (ok) "ok" else "other", names = nms)
}

# 1本の論文について、候補プロフィールに紐付いた著者の判定行を返す
judge_work <- function(w, who, r) {
  wtype <- if (is.null(w$type)) NA_character_ else w$type
  n_au  <- length(w$authorships)   # 100以上は途中まで（切れている場合あり）
  fld <- if (is.null(w$primary_topic$field$display_name)) NA_character_ else w$primary_topic$field$display_name
  sub <- if (is.null(w$primary_topic$subfield$display_name)) NA_character_ else w$primary_topic$subfield$display_name
  hits <- Filter(function(a) !is.null(a$author$id) && short(a$author$id) %in% r$ids,
                 w$authorships)
  if (length(hits) == 0) {
    # 著者一覧が途中で切れていて、該当の著者が見つからない論文
    return(data.frame(researcher = who, profile_id = NA_character_, work_id = w$id,
                      year = w$publication_year, printed_name = NA_character_,
                      affiliation = NA_character_, orcid_match = NA_character_,
                      work_type = wtype, n_authors = n_au, field = fld, subfield = sub,
                      surname_match = NA,
                      status = "要確認", reason = "著者一覧が途中で切れている",
                      stringsAsFactors = FALSE))
  }
  do.call(rbind, lapply(hits, function(a) {
    nm  <- if (is.null(a$raw_author_name)) NA_character_ else a$raw_author_name
    aff <- affiliation_status(a)
    raw_orcid <- if (is.null(a$raw_orcid)) "" else short(a$raw_orcid)
    orcid_match <- if (raw_orcid == "") "なし" else if (raw_orcid %in% r$orcids) "一致" else "不一致"
    surname <- !is.na(nm) && grepl(r$name, nm, ignore.case = TRUE)
    reasons <- character(0)
    if (!is.na(wtype) && wtype %in% EXCLUDE_TYPES) {
      status <- "対象外"; reasons <- paste0("論文以外の種類（", wtype, "）")
    } else if (!surname) {
      status <- "別人（除外）"; reasons <- "姓が不一致"
    } else {
      if (!given_name_ok(nm, r)) reasons <- c(reasons, "名が不一致または不明")
      if (aff$status == "none")  reasons <- c(reasons, "所属情報なし")
      if (aff$status == "other") reasons <- c(reasons, "所属がROR不一致")
      if (orcid_match == "不一致") reasons <- c(reasons, paste0("ORCIDが本人と異なる（", raw_orcid, "）"))
      status <- if (length(reasons) == 0) "本人" else "要確認"
    }
    data.frame(researcher = who, profile_id = short(a$author$id), work_id = w$id,
               year = w$publication_year, printed_name = nm, affiliation = aff$names,
               orcid_match = orcid_match, work_type = wtype, n_authors = n_au,
               field = fld, subfield = sub,
               surname_match = surname, status = status,
               reason = paste(reasons, collapse = "; "), stringsAsFactors = FALSE)
  }))
}

# ---- 1人分の論文を集めて、名前と所属で本人かどうかを判定 ----
check_researcher <- function(who, r) {
  raw <- suppressWarnings(
    oa_fetch(entity = "works", author.id = r$ids,
             from_publication_date = FROM, to_publication_date = TO,
             output = "list")
  )
  bind_rows(lapply(raw, judge_work, who = who, r = r))
}

detail <- bind_rows(lapply(names(researchers), function(who) {
  message("取得中: ", who)
  check_researcher(who, researchers[[who]])
}))

# ---- 著者一覧が切れた論文を1件ずつ取り直して再判定（著者一覧が切れない） ----
pending_idx <- which(is.na(detail$profile_id))
replacements <- list()
for (i in pending_idx) {
  who <- detail$researcher[i]; r <- researchers[[who]]
  w <- tryCatch(suppressWarnings(oa_fetch(identifier = sub(".*/", "", detail$work_id[i]),
                                          output = "list")), error = function(e) NULL)
  if (is.null(w)) next
  if (is.null(w$authorships)) w <- w[[1]]   # 1件取得時の形の違いに対応
  res <- judge_work(w, who, r)
  if (!is.na(res$profile_id[1])) replacements[[length(replacements) + 1]] <- res
}
if (length(replacements) > 0) {
  solved <- bind_rows(replacements)
  detail <- bind_rows(detail[!(is.na(detail$profile_id) &
                                 detail$work_id %in% solved$work_id), ], solved)
}

# ---- 分野（subfield）の照合 ----
# 「本人」の論文で SUBFIELD_MIN 本以上ある分野を、その研究者の主な分野とする
main_fields <- detail |>
  filter(status == "本人", !is.na(subfield)) |>
  distinct(researcher, work_id, subfield) |>
  count(researcher, subfield) |>
  filter(n >= SUBFIELD_MIN) |>
  transmute(researcher, subfield, .main = TRUE)
detail <- detail |>
  left_join(main_fields, by = c("researcher", "subfield")) |>
  mutate(subfield_match = ifelse(is.na(subfield), "不明", ifelse(!is.na(.main), "一致", "不一致"))) |>
  select(-.main)
idx <- detail$status == "要確認" & detail$subfield_match == "不一致"
detail$reason[idx] <- ifelse(detail$reason[idx] == "", "分野が主な分野と異なる",
                             paste0(detail$reason[idx], "; 分野が主な分野と異なる"))

# ---- プロフィールの基本情報（表示名・ORCID） ----
all_ids <- unlist(lapply(researchers, `[[`, "ids"))
meta <- suppressWarnings(oa_fetch(entity = "authors", identifier = all_ids)) |>
  transmute(profile_id = sub(".*/", "", id), display_name,
            orcid = sub(".*/", "", orcid), works_count)

# 論文ごとの最終判定（本人 ＞ 要確認 ＞ 別人）。同じ論文が複数プロフィールに出ても1本として数える
work_status <- detail |>
  mutate(.rank = match(status, c("本人", "要確認", "別人（除外）", "対象外"))) |>
  arrange(.rank) |>
  distinct(researcher, work_id, .keep_all = TRUE)

# 「本人」の論文のサブフィールド上位3（本数つき）を文字列にする
top_subfields <- function(subfield, work_id, status) {
  ok <- status == "本人" & !is.na(subfield)
  tb <- sort(table(subfield[ok & !duplicated(work_id)]), decreasing = TRUE)
  tb <- head(tb, 3)
  paste0(names(tb), "(", as.integer(tb), ")", collapse = "; ")
}

# ---- 表1：プロフィールごとの名寄せ結果 ----
profile_summary <- detail |>
  filter(!is.na(profile_id)) |>
  group_by(researcher, profile_id) |>
  summarise(期間内の論文 = n_distinct(work_id),
            本人 = n_distinct(work_id[status == "本人"]),
            要確認 = n_distinct(work_id[status == "要確認"]),
            別人除外 = n_distinct(work_id[status == "別人（除外）"]),
            対象外 = n_distinct(work_id[status == "対象外"]),
            除外した論文上の名前 = paste(head(names(sort(table(printed_name[status == "別人（除外）"]),
                                                    decreasing = TRUE)), 5), collapse = "; "),
            `主なサブフィールド（上位3）` = top_subfields(subfield, work_id, status),
            .groups = "drop") |>
  left_join(meta, by = "profile_id") |>
  select(researcher, profile_id, display_name, orcid, 全期間の論文数 = works_count,
         期間内の論文, 本人, 要確認, 別人除外, 対象外, 除外した論文上の名前,
         `主なサブフィールド（上位3）`)

# ---- 表2：研究者ごとのまとめ（論文ごとの最終判定。3つの合計が取得した論文数になる） ----
researcher_summary <- work_status |>
  group_by(researcher) |>
  summarise(確認済みの論文 = sum(status == "本人"),
            要確認 = sum(status == "要確認"),
            別人として除外 = sum(status == "別人（除外）"),
            `論文以外（対象外）` = sum(status == "対象外"),
            `分野が主な分野と異なる（本人）` = sum(status == "本人" & subfield_match == "不一致"),
            `分野が主な分野と異なる（要確認）` = sum(status == "要確認" & subfield_match == "不一致"),
            .groups = "drop") |>
  left_join(
    detail |>
      group_by(researcher) |>
      summarise(候補プロフィール数 = n_distinct(profile_id, na.rm = TRUE),
                `参考：姓一致のみ（従来基準）` = n_distinct(work_id[surname_match %in% TRUE]),
                .groups = "drop"),
    by = "researcher") |>
  select(researcher, 候補プロフィール数, 確認済みの論文, 要確認, 別人として除外,
         `論文以外（対象外）`, `分野が主な分野と異なる（本人）`,
         `分野が主な分野と異なる（要確認）`, `参考：姓一致のみ（従来基準）`)

# ---- 表3：確認済み論文数の推移（研究者×年） ----
by_year <- work_status |>
  filter(status == "本人") |>
  count(researcher, year) |>
  tidyr::pivot_wider(names_from = year, values_from = n, values_fill = 0)

# ---- 表4：研究者ごとの主な分野（「本人」の論文のサブフィールド別の本数、上位10） ----
subfield_table <- work_status |>
  filter(status == "本人", !is.na(subfield)) |>
  count(researcher, field, subfield, name = "本数") |>
  group_by(researcher) |>
  mutate(`割合(%)` = round(本数 / sum(本数) * 100, 1),
         主な分野 = ifelse(本数 >= SUBFIELD_MIN, "○", "")) |>
  arrange(researcher, desc(本数)) |>
  slice_head(n = 10) |>
  ungroup()

# ---- 表示 ----
cat("\n===== 表1：プロフィールごとの名寄せ結果（", FROM, "〜", TO, "）=====\n")
print(as_tibble(profile_summary), n = Inf, width = Inf)
cat("\n===== 表2：研究者ごとのまとめ =====\n")
print(as_tibble(researcher_summary), n = Inf, width = Inf)
cat("\n===== 表3：確認済み論文数の推移 =====\n")
print(as_tibble(by_year), n = Inf, width = Inf)
cat("\n===== 表4：研究者ごとの主な分野（上位10） =====\n")
print(as_tibble(subfield_table), n = Inf, width = Inf)

# ---- 保存（Excel で開ける形式） ----
write.csv(profile_summary,    file.path(OUT, "name_check_profiles.csv"),   row.names = FALSE, fileEncoding = "UTF-8")
write.csv(researcher_summary, file.path(OUT, "name_check_summary.csv"),    row.names = FALSE, fileEncoding = "UTF-8")
write.csv(by_year,            file.path(OUT, "name_check_by_year.csv"),    row.names = FALSE, fileEncoding = "UTF-8")
write.csv(detail,             file.path(OUT, "name_check_detail.csv"),     row.names = FALSE, fileEncoding = "UTF-8")
write.csv(subfield_table,     file.path(OUT, "name_check_subfields.csv"),  row.names = FALSE, fileEncoding = "UTF-8")
cat("\n結果を保存しました:", OUT, "\n")
