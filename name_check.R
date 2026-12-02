# ============================================================
# 研究者の名寄せ結果を確認するスクリプト（OpenAlex × openalexR）
#   - 候補プロフィールごとに「本人の論文」「別人の論文」「要確認」を集計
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

# ---- 名寄せの候補（プロフィールID）と、論文上の名前のパターン ----
researchers <- list(
  Eguchi = list(ids = c("A5073472318", "A5103169151", "A5126971294", "A5160652577",
                        "A5146829690", "A5137221540", "A5037889237"),
                name = "Eguchi|江口"),
  Ikebe  = list(ids = c("A5030387640"),
                name = "Ikebe|池邉|池邊|池辺"),
  Nakano = list(ids = c("A5033485690", "A5085320533", "A5131482474",
                        "A5145539073", "A5041082056"),
                name = "Nakano|中野")
)

# ---- 1人分の論文を集めて、論文上の名前で本人かどうかを判定 ----
check_researcher <- function(who, r) {
  raw <- suppressWarnings(
    oa_fetch(entity = "works", author.id = r$ids,
             from_publication_date = FROM, to_publication_date = TO,
             output = "list")
  )
  rows <- lapply(raw, function(w) {
    hits <- Filter(function(a) {
      !is.null(a$author$id) && any(sapply(r$ids, grepl, x = a$author$id))
    }, w$authorships)
    if (length(hits) == 0) {
      # 著者一覧が途中で切れていて、該当の著者が見つからない論文
      return(data.frame(researcher = who, profile_id = NA, work_id = w$id,
                        year = w$publication_year, printed_name = NA,
                        status = "要確認（著者一覧が途中で切れている）"))
    }
    do.call(rbind, lapply(hits, function(a) {
      nm <- if (is.null(a$raw_author_name)) NA else a$raw_author_name
      data.frame(researcher = who,
                 profile_id = sub(".*/", "", a$author$id),
                 work_id = w$id, year = w$publication_year,
                 printed_name = nm,
                 status = ifelse(!is.na(nm) & grepl(r$name, nm, ignore.case = TRUE),
                                 "本人", "別人（除外）"))
    }))
  })
  bind_rows(rows)
}

detail <- bind_rows(lapply(names(researchers), function(who) {
  message("取得中: ", who)
  check_researcher(who, researchers[[who]])
}))

# ---- 「要確認」の論文を1件ずつ取り直して再判定（著者一覧が切れない） ----
pending_idx <- which(startsWith(detail$status, "要確認"))
for (i in pending_idx) {
  who <- detail$researcher[i]; r <- researchers[[who]]
  w <- tryCatch(suppressWarnings(oa_fetch(identifier = sub(".*/", "", detail$work_id[i]),
                                          output = "list")), error = function(e) NULL)
  if (is.null(w)) next
  if (is.null(w$authorships)) w <- w[[1]]   # 1件取得時の形の違いに対応
  hits <- Filter(function(a) !is.null(a$author$id) && any(sapply(r$ids, grepl, x = a$author$id)),
                 w$authorships)
  if (length(hits) == 0) next
  nm <- paste(sapply(hits, `[[`, "raw_author_name"), collapse = "; ")
  detail$profile_id[i]   <- sub(".*/", "", hits[[1]]$author$id)
  detail$printed_name[i] <- nm
  detail$status[i] <- ifelse(grepl(r$name, nm, ignore.case = TRUE), "本人", "別人（除外）")
}

# ---- プロフィールの基本情報（表示名・ORCID） ----
all_ids <- unlist(lapply(researchers, `[[`, "ids"))
meta <- suppressWarnings(oa_fetch(entity = "authors", identifier = all_ids)) |>
  transmute(profile_id = sub(".*/", "", id), display_name,
            orcid = sub(".*/", "", orcid), works_count)

# ---- 表1：プロフィールごとの名寄せ結果 ----
profile_summary <- detail |>
  filter(!is.na(profile_id)) |>
  group_by(researcher, profile_id) |>
  summarise(期間内の論文 = n_distinct(work_id),
            本人 = n_distinct(work_id[status == "本人"]),
            別人除外 = n_distinct(work_id[status == "別人（除外）"]),
            除外した論文上の名前 = paste(head(names(sort(table(printed_name[status == "別人（除外）"]),
                                                    decreasing = TRUE)), 5), collapse = "; "),
            .groups = "drop") |>
  left_join(meta, by = "profile_id") |>
  select(researcher, profile_id, display_name, orcid, 全期間の論文数 = works_count,
         期間内の論文, 本人, 別人除外, 除外した論文上の名前)

# ---- 表2：研究者ごとのまとめ（重複を除いた確認済み論文数） ----
researcher_summary <- detail |>
  group_by(researcher) |>
  summarise(候補プロフィール数 = n_distinct(profile_id, na.rm = TRUE),
            確認済みの論文 = n_distinct(work_id[status == "本人"]),
            別人として除外 = n_distinct(work_id[status == "別人（除外）"]),
            要確認 = n_distinct(work_id[startsWith(status, "要確認")]),
            .groups = "drop")

# ---- 表3：確認済み論文数の推移（研究者×年） ----
by_year <- detail |>
  filter(status == "本人") |>
  distinct(researcher, work_id, year) |>
  count(researcher, year) |>
  tidyr::pivot_wider(names_from = year, values_from = n, values_fill = 0)

# ---- 表示 ----
cat("\n===== 表1：プロフィールごとの名寄せ結果（", FROM, "〜", TO, "）=====\n")
print(as_tibble(profile_summary), n = Inf, width = Inf)
cat("\n===== 表2：研究者ごとのまとめ =====\n")
print(as_tibble(researcher_summary), n = Inf, width = Inf)
cat("\n===== 表3：確認済み論文数の推移 =====\n")
print(as_tibble(by_year), n = Inf, width = Inf)

# ---- 保存（Excel で開ける形式） ----
write.csv(profile_summary,    file.path(OUT, "name_check_profiles.csv"),   row.names = FALSE, fileEncoding = "UTF-8")
write.csv(researcher_summary, file.path(OUT, "name_check_summary.csv"),    row.names = FALSE, fileEncoding = "UTF-8")
write.csv(by_year,            file.path(OUT, "name_check_by_year.csv"),    row.names = FALSE, fileEncoding = "UTF-8")
write.csv(detail,             file.path(OUT, "name_check_detail.csv"),     row.names = FALSE, fileEncoding = "UTF-8")
cat("\n結果を保存しました:", OUT, "\n")
