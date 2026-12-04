#!/usr/bin/env bash
# fix-wp-keys.sh - Dựng lại PRIMARY KEY, AUTO_INCREMENT và index cho database WordPress
#
#
# Cách dùng:
#   ./fix-wp-keys.sh                       # nhập tay: database, user, host, mật khẩu, prefix
#   ./fix-wp-keys.sh --wpconfig /home/USER/public_html/wp-config.php
#   ./fix-wp-keys.sh DB_NAME --user DB_USER [--pass PASS] [--host localhost] [--prefix wp_]
#
# Tùy chọn:
#   --dry-run    chỉ in lệnh, không ghi gì vào database
#   --no-backup  bỏ qua bước backup
#   --safe       KHÔNG ép sửa (bỏ qua bảng có ID trùng thay vì dựng lại)
#
# Bảng bị dựng lại luôn được giữ bản cũ tên <bảng>_broken_<ngày giờ> để rollback.

set -u

FORCE=1
SURROGATE=1
REPAIR=1
HAVE_USER=0
DB=""
WPC=""
PREFIX=""
DRY=0
BACKUP=1
MYARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --user)      MYARGS+=("-u" "$2"); HAVE_USER=1; shift 2 ;;
    --pass)      export MYSQL_PWD="$2"; shift 2 ;;
    --host)      MYARGS+=("-h" "$2"); shift 2 ;;
    --wpconfig)  WPC="$2"; shift 2 ;;
    --prefix)    PREFIX="$2"; shift 2 ;;
    --dry-run)   DRY=1; shift ;;
    --no-backup) BACKUP=0; shift ;;
    --safe)      FORCE=0; REPAIR=0; SURROGATE=0; shift ;;
    --repair|--force|--surrogate) shift ;;   # mặc định đã bật
    -h|--help)   sed -n '2,/^$/p' "$0"; exit 0 ;;
    *)           if [ -z "$DB" ]; then DB="$1"; shift; else echo "Tham số lạ: $1"; exit 1; fi ;;
  esac
done

# Lấy thông tin kết nối từ wp-config.php nếu có
if [ -n "$WPC" ]; then
  [ -r "$WPC" ] || { echo "Không đọc được $WPC"; exit 1; }
  wpget() { sed -nE "s/^[[:space:]]*define\([[:space:]]*['\"]$1['\"][[:space:]]*,[[:space:]]*['\"](.*)['\"][[:space:]]*\).*/\1/p" "$WPC" | head -n1; }
  [ -z "$DB" ] && DB=$(wpget DB_NAME)
  WU=$(wpget DB_USER); WP=$(wpget DB_PASSWORD); WH=$(wpget DB_HOST)
  [ -n "$WU" ] && { MYARGS+=("-u" "$WU"); HAVE_USER=1; }
  [ -n "$WP" ] && export MYSQL_PWD="$WP"
  if [ -n "$WH" ]; then
    case "$WH" in
      *:*) MYARGS+=("-h" "${WH%%:*}" "-P" "${WH##*:}") ;;
      *)   MYARGS+=("-h" "$WH") ;;
    esac
  fi
fi

# Chế độ nhập tay: thiếu thông tin thì hỏi (Enter để bỏ qua / dùng mặc định)
if [ -t 0 ] && { [ -z "$DB" ] || [ "$HAVE_USER" = "0" ]; }; then
  echo "== Nhập thông tin kết nối =="
  if [ -z "$DB" ]; then read -rp "Tên database: " DB; fi
  if [ "$HAVE_USER" = "0" ]; then
    read -rp "User database: " IN_USER
    if [ -n "$IN_USER" ]; then MYARGS+=("-u" "$IN_USER"); HAVE_USER=1; fi
    read -rp "Host [localhost]: " IN_HOST
    MYARGS+=("-h" "${IN_HOST:-localhost}")
  fi
  if [ -z "${MYSQL_PWD:-}" ]; then
    read -rsp "Mật khẩu: " MYSQL_PWD; echo
    export MYSQL_PWD
  fi
  if [ -z "$PREFIX" ]; then
    read -rp "Prefix bảng (vd wp_, để trống = tự dò): " PREFIX
  fi
  echo
fi

[ -z "$DB" ] && { echo "Thiếu tên database. Xem: $0 --help"; exit 1; }

# ---------- Hàm tiện ích ----------
q()  { mysql "${MYARGS[@]}" -N -B -e "$1" "$DB" 2>&1; }
qi() { q "$1" | tail -n 1; }

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_OFF=$'\033[0m'
ok()   { echo "${C_GRN}[OK]${C_OFF}   $*"; }
warn() { echo "${C_YEL}[WARN]${C_OFF} $*"; }
err()  { echo "${C_RED}[LỖI]${C_OFF} $*"; }

table_exists() { [ "$(qi "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$1'")" = "1" ]; }
has_pk()       { [ "$(qi "SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$1' AND INDEX_NAME='PRIMARY'")" != "0" ]; }
has_idx()      { [ "$(qi "SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$1' AND INDEX_NAME='$2'")" != "0" ]; }
has_ai()       { [ "$(qi "SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$1' AND COLUMN_NAME='$2' AND EXTRA LIKE '%auto_increment%'")" != "0" ]; }
col_type()     { qi "SELECT COLUMN_TYPE FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$1' AND COLUMN_NAME='$2'"; }
list_nopk()    { q "SELECT t.TABLE_NAME FROM information_schema.TABLES t WHERE t.TABLE_SCHEMA='$DB' AND t.TABLE_TYPE='BASE TABLE' AND NOT EXISTS (SELECT 1 FROM information_schema.STATISTICS s WHERE s.TABLE_SCHEMA=t.TABLE_SCHEMA AND s.TABLE_NAME=t.TABLE_NAME AND s.INDEX_NAME='PRIMARY') AND t.TABLE_NAME NOT LIKE '%\\\\_broken\\\\_%' AND t.TABLE_NAME NOT LIKE '%\\\\_fixnew' ORDER BY t.TABLE_NAME"; }
dup_count()    { qi "SELECT COUNT(*) FROM (SELECT 1 FROM \`$1\` GROUP BY $2 HAVING COUNT(*)>1) x"; }
zero_count()   { qi "SELECT COUNT(*) FROM \`$1\` WHERE \`$2\` IS NULL OR \`$2\`=0"; }

run_alter() {
  local sql="$1"
  if [ "$DRY" = "1" ]; then
    echo "   (dry-run) $sql"
    return 0
  fi
  local out
  out=$(q "$sql")
  if echo "$out" | grep -qi "^ERROR"; then
    err "$out"
    return 1
  fi
  return 0
}

# ---------- Kiểm tra kết nối ----------
if ! mysql "${MYARGS[@]}" -N -B -e "SELECT 1" "$DB" >/dev/null 2>&1; then
  err "Không kết nối được database '$DB'. Kiểm tra --user/--pass/--host."
  exit 1
fi

# ---------- Backup ----------
if [ "$BACKUP" = "1" ] && [ "$DRY" = "0" ]; then
  BK="./${DB}_before_fix_$(date +%Y%m%d_%H%M%S).sql.gz"
  echo "Đang backup -> $BK"
  if { mysqldump "${MYARGS[@]}" --single-transaction --skip-lock-tables --no-tablespaces "$DB" 2>/dev/null \
       || mysqldump "${MYARGS[@]}" --single-transaction --skip-lock-tables "$DB" 2>/dev/null; } | gzip > "$BK" && [ -s "$BK" ] && [ "$(zcat "$BK" | wc -c)" -gt 1000 ]; then
    ok "Backup xong ($(du -h "$BK" | cut -f1))"
  else
    err "Backup thất bại. Dừng lại (dùng --no-backup nếu chắc chắn muốn bỏ qua)."
    exit 1
  fi
fi

# ---------- Dò prefix ----------
if [ -n "$PREFIX" ]; then
  PREFIXES=("$PREFIX")
else
  mapfile -t PREFIXES < <(q "SELECT REPLACE(TABLE_NAME,'options','') FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND COLUMN_NAME='option_name' AND TABLE_NAME LIKE '%\\_options'" | grep -v '^ERROR')
fi

if [ ${#PREFIXES[@]} -eq 0 ]; then
  err "Không dò được prefix. Truyền thủ công bằng --prefix."
  exit 1
fi
echo "Prefix tìm thấy: ${PREFIXES[*]}"

# ---------- Định nghĩa bảng core ----------
# Định dạng: bảng | cột khóa chính | cột AUTO_INCREMENT | index (TYPE:tên:cột ; ...)
SPECS=(
"options|option_id|option_id|UNIQUE:option_name:option_name;KEY:autoload:autoload"
"posts|ID|ID|KEY:post_name:post_name(191);KEY:type_status_date:post_type,post_status,post_date,ID;KEY:post_parent:post_parent;KEY:post_author:post_author"
"postmeta|meta_id|meta_id|KEY:post_id:post_id;KEY:meta_key:meta_key(191)"
"users|ID|ID|KEY:user_login_key:user_login;KEY:user_nicename:user_nicename;KEY:user_email:user_email"
"usermeta|umeta_id|umeta_id|KEY:user_id:user_id;KEY:meta_key:meta_key(191)"
"comments|comment_ID|comment_ID|KEY:comment_post_ID:comment_post_ID;KEY:comment_approved_date_gmt:comment_approved,comment_date_gmt;KEY:comment_date_gmt:comment_date_gmt;KEY:comment_parent:comment_parent;KEY:comment_author_email:comment_author_email(10)"
"commentmeta|meta_id|meta_id|KEY:comment_id:comment_id;KEY:meta_key:meta_key(191)"
"terms|term_id|term_id|KEY:slug:slug(191);KEY:name:name(191)"
"term_taxonomy|term_taxonomy_id|term_taxonomy_id|UNIQUE:term_id_taxonomy:term_id,taxonomy;KEY:taxonomy:taxonomy"
"termmeta|meta_id|meta_id|KEY:term_id:term_id;KEY:meta_key:meta_key(191)"
"term_relationships|object_id,term_taxonomy_id||KEY:term_taxonomy_id:term_taxonomy_id"
"links|link_id|link_id|KEY:link_visible:link_visible"
# --- Plugin: Action Scheduler / WooCommerce / Rank Math / Wordfence / LiteSpeed ---
"actionscheduler_actions|action_id|action_id|"
"actionscheduler_claims|claim_id|claim_id|"
"actionscheduler_groups|group_id|group_id|"
"actionscheduler_logs|log_id|log_id|"
"litespeed_img_optming|id|id|"
"rank_math_404_logs|id|id|"
"rank_math_analytics_gsc|id|id|"
"rank_math_analytics_keyword_manager|id|id|"
"rank_math_analytics_objects|id|id|"
"rank_math_internal_links|id|id|"
"rank_math_internal_meta|object_id||"
"rank_math_redirections|id|id|"
"rank_math_redirections_cache|id|id|"
"wc_admin_notes|note_id|note_id|"
"wc_admin_note_actions|action_id|action_id|"
"wc_category_lookup|category_tree_id,category_id||"
"wc_customer_lookup|customer_id|customer_id|"
"wc_download_log|download_log_id|download_log_id|"
"wc_orders|id||"
"wc_orders_meta|id|id|"
"wc_order_addresses|id|id|"
"wc_order_coupon_lookup|order_id,coupon_id||"
"wc_order_operational_data|id|id|"
"wc_order_product_lookup|order_item_id||"
"wc_order_stats|order_id||"
"wc_order_tax_lookup|order_id,tax_rate_id||"
"wc_product_download_directories|url_id|url_id|"
"wc_product_meta_lookup|product_id||"
"wc_rate_limits|rate_limit_id|rate_limit_id|"
"wc_reserved_stock|order_id,product_id||"
"wc_tax_rate_classes|tax_rate_class_id|tax_rate_class_id|"
"wc_webhooks|webhook_id|webhook_id|"
"wfauditevents|id|id|"
"wfblocks7|id|id|"
"wfconfig|name||"
)

FIXED=0; SKIPPED=0; FAILED=0; REPAIRED=0

# ---------- Sửa ID trùng / ID=0 (chỉ khi --repair) ----------
repair_options() {
  local t="$1"
  table_exists "$t" || return 0
  has_pk "$t" && return 0
  local d z dn
  d=$(dup_count "$t" "\`option_id\`"); z=$(zero_count "$t" option_id); dn=$(dup_count "$t" "\`option_name\`")
  if [ "$d" = "0" ] && [ "$z" = "0" ] && [ "$dn" = "0" ]; then return 0; fi
  warn "$t: option_id trùng=$d, option_id=0/NULL=$z, option_name trùng=$dn -> dựng lại bảng"
  REPAIRED=1

  local n="${t}_fixnew" b="${t}_broken_$(date +%Y%m%d%H%M%S)" ctype
  ctype=$(col_type "$t" option_id)
  local cl="MODIFY \`option_id\` $ctype NOT NULL AUTO_INCREMENT, ADD PRIMARY KEY (\`option_id\`)"
  has_idx "$t" option_name || cl="$cl, ADD UNIQUE KEY \`option_name\` (\`option_name\`)"
  has_idx "$t" autoload    || cl="$cl, ADD KEY \`autoload\` (\`autoload\`)"

  run_alter "DROP TABLE IF EXISTS \`$n\`" || return 1
  run_alter "CREATE TABLE \`$n\` LIKE \`$t\`" || return 1
  run_alter "ALTER TABLE \`$n\` $cl" || return 1
  # 1) dòng có option_id hợp lệ và duy nhất -> giữ nguyên ID
  run_alter "INSERT IGNORE INTO \`$n\` (option_id,option_name,option_value,autoload) SELECT o.option_id,o.option_name,o.option_value,o.autoload FROM \`$t\` o JOIN (SELECT option_id FROM \`$t\` WHERE option_id>0 GROUP BY option_id HAVING COUNT(*)=1) u ON u.option_id=o.option_id ORDER BY o.option_id" || return 1
  # 2) dòng ID=0/NULL/trùng -> cấp ID mới; trùng option_name thì bị loại (giữ dòng đã vào trước)
  run_alter "INSERT IGNORE INTO \`$n\` (option_name,option_value,autoload) SELECT o.option_name,o.option_value,o.autoload FROM \`$t\` o WHERE o.option_id IS NULL OR o.option_id=0 OR o.option_id IN (SELECT option_id FROM (SELECT option_id FROM \`$t\` GROUP BY option_id HAVING COUNT(*)>1) x)" || return 1

  if [ "$DRY" = "0" ]; then
    local want have total
    want=$(qi "SELECT COUNT(DISTINCT option_name) FROM \`$t\`"); have=$(qi "SELECT COUNT(*) FROM \`$n\`"); total=$(qi "SELECT COUNT(*) FROM \`$t\`")
    if [ "$want" != "$have" ]; then
      err "$t: số dòng sau sửa ($have) khác số option_name duy nhất ($want) -> HỦY, giữ nguyên bảng cũ (bảng tạm: $n)"
      return 1
    fi
    ok "$t: $total dòng -> $have dòng (loại $((total-have)) dòng trùng option_name)"
  fi
  run_alter "RENAME TABLE \`$t\` TO \`$b\`, \`$n\` TO \`$t\`" || return 1
  ok "$t: đã thay bảng mới, bản cũ giữ ở \`$b\` (xóa tay khi chắc chắn site chạy ổn)"
}

repair_posts() {
  local t="$1" m="${1%posts}postmeta"
  table_exists "$t" || return 0
  has_pk "$t" && return 0
  local d z nz
  d=$(dup_count "$t" "\`ID\`"); z=$(zero_count "$t" ID)
  if [ "$d" = "0" ] && [ "$z" = "0" ]; then return 0; fi
  nz=$(qi "SELECT COUNT(*) FROM (SELECT ID FROM \`$t\` WHERE ID>0 GROUP BY ID HAVING COUNT(*)>1) x")
  warn "$t: ID trùng=$d, ID=0/NULL=$z. Các dòng liên quan:"
  q "SELECT ID, post_type, post_status, post_date, LEFT(post_title,50) FROM \`$t\` WHERE ID IS NULL OR ID=0 OR ID IN (SELECT ID FROM (SELECT ID FROM \`$t\` GROUP BY ID HAVING COUNT(*)>1) x) LIMIT 30" | sed 's/^/     /'
  if [ "$nz" != "0" ]; then
    if [ "$FORCE" = "1" ]; then
      warn "$t: có $nz ID > 0 bị trùng thật -> ÉP đánh lại ID (các bài trùng ID đều nhận ID mới, meta/term cũ của chúng có thể không khớp, cần kiểm tra)"
      force_renumber "$t" ID
      return $?
    fi
    err "$t: có $nz ID > 0 bị trùng thật (2 bài khác nhau cùng ID) -> chạy với --force để ép sửa"
    return 1
  fi
  # Chỉ trùng do ID=0: cấp ID mới = MAX+1
  REPAIRED=1
  run_alter "SET @m := (SELECT MAX(ID) FROM \`$t\`); UPDATE \`$t\` SET ID = (@m := @m + 1) WHERE ID IS NULL OR ID = 0" || return 1
  ok "$t: đã cấp ID mới cho $z dòng ID=0"
  if table_exists "$m"; then
    local orphan; orphan=$(qi "SELECT COUNT(*) FROM \`$m\` WHERE post_id=0")
    [ "$orphan" != "0" ] && warn "$m: có $orphan dòng meta post_id=0 (của bài ID=0 cũ) - đã mồ côi, kiểm tra/xóa thủ công"
  fi
}

# ---------- Chế độ --force ----------
# Dựng lại bảng: dòng có ID hợp lệ & duy nhất giữ nguyên ID, dòng ID=0/NULL/trùng được cấp ID mới
force_renumber() {
  local t="$1" c="$2"
  local n="${t}_fixnew" b="${t}_broken_$(date +%Y%m%d%H%M%S)" ctype cols allc
  ctype=$(col_type "$t" "$c")
  cols=$(qi "SET SESSION group_concat_max_len=1000000; SELECT GROUP_CONCAT(CONCAT('\`',COLUMN_NAME,'\`') ORDER BY ORDINAL_POSITION SEPARATOR ',') FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$t' AND COLUMN_NAME<>'$c'")
  allc="\`$c\`${cols:+,$cols}"
  run_alter "DROP TABLE IF EXISTS \`$n\`" || return 1
  run_alter "CREATE TABLE \`$n\` LIKE \`$t\`" || return 1
  run_alter "ALTER TABLE \`$n\` MODIFY \`$c\` $ctype NOT NULL AUTO_INCREMENT, ADD PRIMARY KEY (\`$c\`)" || return 1
  run_alter "INSERT INTO \`$n\` ($allc) SELECT $allc FROM \`$t\` WHERE \`$c\` IN (SELECT x.\`$c\` FROM (SELECT \`$c\` FROM \`$t\` WHERE \`$c\`>0 GROUP BY \`$c\` HAVING COUNT(*)=1) x) ORDER BY \`$c\`" || return 1
  if [ -n "$cols" ]; then
    run_alter "INSERT INTO \`$n\` ($cols) SELECT $cols FROM \`$t\` WHERE \`$c\` IS NULL OR \`$c\`=0 OR \`$c\` IN (SELECT x.\`$c\` FROM (SELECT \`$c\` FROM \`$t\` GROUP BY \`$c\` HAVING COUNT(*)>1) x)" || return 1
  fi
  if [ "$DRY" = "0" ]; then
    local total have
    total=$(qi "SELECT COUNT(*) FROM \`$t\`"); have=$(qi "SELECT COUNT(*) FROM \`$n\`")
    if [ "$total" != "$have" ]; then
      err "$t: số dòng sau sửa ($have) khác ban đầu ($total) -> HỦY, giữ nguyên bảng cũ (bảng tạm: $n)"
      return 1
    fi
    ok "$t: đã đánh lại ID cho $total dòng"
  fi
  run_alter "RENAME TABLE \`$t\` TO \`$b\`, \`$n\` TO \`$t\`" || return 1
  [ "$DRY" = "0" ] && ok "$t: bản cũ giữ ở \`$b\`"
  REPAIRED=1
  return 0
}

# Khóa chính ghép bị trùng dòng: dựng lại bảng, giữ 1 dòng cho mỗi khóa
force_dedupe() {
  local t="$1" pkq="$2"
  local n="${t}_fixnew" b="${t}_broken_$(date +%Y%m%d%H%M%S)"
  run_alter "DROP TABLE IF EXISTS \`$n\`" || return 1
  run_alter "CREATE TABLE \`$n\` LIKE \`$t\`" || return 1
  run_alter "ALTER TABLE \`$n\` ADD PRIMARY KEY ($pkq)" || return 1
  run_alter "INSERT IGNORE INTO \`$n\` SELECT * FROM \`$t\`" || return 1
  if [ "$DRY" = "0" ]; then
    local total have
    total=$(qi "SELECT COUNT(*) FROM \`$t\`"); have=$(qi "SELECT COUNT(*) FROM \`$n\`")
    ok "$t: $total dòng -> $have dòng (loại $((total-have)) dòng trùng khóa)"
  fi
  run_alter "RENAME TABLE \`$t\` TO \`$b\`, \`$n\` TO \`$t\`" || return 1
  [ "$DRY" = "0" ] && ok "$t: bản cũ giữ ở \`$b\`"
  REPAIRED=1
  return 0
}

# Bảng không có trong danh sách: tự đoán cột khóa
force_generic() {
  local t="$1" idc="" ctype first fname ftype
  # 1) cột tên "id" kiểu số nguyên
  if [ "$(qi "SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$t' AND COLUMN_NAME='id' AND DATA_TYPE IN ('int','bigint','mediumint','smallint')")" != "0" ]; then
    local d z
    d=$(dup_count "$t" "\`id\`"); z=$(zero_count "$t" id)
    if [ "$d" = "0" ] && [ "$z" = "0" ]; then
      ctype=$(col_type "$t" id)
      run_alter "ALTER TABLE \`$t\` MODIFY \`id\` $ctype NOT NULL AUTO_INCREMENT, ADD PRIMARY KEY (\`id\`)" && { ok "$t: PRIMARY KEY + AUTO_INCREMENT trên cột id"; FIXED=$((FIXED+1)); return 0; }
      return 1
    fi
    warn "$t: cột id có trùng=$d, =0/NULL=$z -> ép đánh lại ID"
    force_renumber "$t" id && { FIXED=$((FIXED+1)); return 0; }
    return 1
  fi
  # 2) cột đầu tiên kiểu số nguyên, tên kết thúc bằng id, dữ liệu duy nhất
  first=$(qi "SELECT CONCAT(COLUMN_NAME,'|',DATA_TYPE) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$t' ORDER BY ORDINAL_POSITION LIMIT 1")
  fname="${first%%|*}"; ftype="${first##*|}"
  case "$ftype" in int|bigint|mediumint|smallint)
    case "$fname" in *id|*ID|*Id)
      if [ "$(dup_count "$t" "\`$fname\`")" = "0" ] && [ "$(zero_count "$t" "$fname")" = "0" ]; then
        ctype=$(col_type "$t" "$fname")
        run_alter "ALTER TABLE \`$t\` MODIFY \`$fname\` $ctype NOT NULL AUTO_INCREMENT, ADD PRIMARY KEY (\`$fname\`)" && { ok "$t: PRIMARY KEY + AUTO_INCREMENT trên cột $fname"; FIXED=$((FIXED+1)); return 0; }
        return 1
      fi ;;
    esac ;;
  esac
  # 3) khóa ghép từ 2-3 cột đầu tiên, nếu không trùng
  local k pk
  for k in 2 3; do
    pk=$(qi "SELECT GROUP_CONCAT(CONCAT('\`',COLUMN_NAME,'\`') ORDER BY ORDINAL_POSITION) FROM (SELECT COLUMN_NAME,ORDINAL_POSITION FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$t' ORDER BY ORDINAL_POSITION LIMIT $k) x")
    if [ -n "$pk" ] && [ "$(dup_count "$t" "$pk")" = "0" ]; then
      run_alter "ALTER TABLE \`$t\` ADD PRIMARY KEY ($pk)" && { ok "$t: PRIMARY KEY ghép ($pk)"; FIXED=$((FIXED+1)); return 0; }
    fi
  done
  # 4) không xác định được
  if [ "$SURROGATE" = "1" ]; then
    run_alter "ALTER TABLE \`$t\` ADD COLUMN \`row_id\` bigint(20) unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY FIRST" && { ok "$t: thêm cột row_id AUTO_INCREMENT làm khóa chính"; FIXED=$((FIXED+1)); return 0; }
    return 1
  fi
  warn "$t: không xác định được khóa chính (cột: $(qi "SELECT GROUP_CONCAT(COLUMN_NAME ORDER BY ORDINAL_POSITION) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME='$t'")). Thêm --surrogate để tự thêm cột row_id."
  SKIPPED=$((SKIPPED+1)); return 1
}

fix_table() {
  local tbl="$1" pk="$2" ai="$3" idx="$4"
  local clauses=()

  if ! table_exists "$tbl"; then
    return 0
  fi

  # --- Khóa chính + AUTO_INCREMENT ---
  local need_pk=0 need_ai=0
  has_pk "$tbl" || need_pk=1
  if [ -n "$ai" ]; then has_ai "$tbl" "$ai" || need_ai=1; fi

  if [ $need_pk = 1 ]; then
    local pkq d z=0
    pkq=$(echo "$pk" | sed 's/[^,]\+/`&`/g')
    d=$(dup_count "$tbl" "$pkq")
    [ -n "$ai" ] && z=$(zero_count "$tbl" "$ai")
    if [ "$d" != "0" ] || [ "$z" != "0" ]; then
      if [ "$FORCE" = "1" ]; then
        warn "$tbl: khóa chính trùng=$d, $ai=0/NULL=$z -> ÉP SỬA"
        if [ -n "$ai" ]; then force_renumber "$tbl" "$ai" || { FAILED=$((FAILED+1)); return 1; }
        else force_dedupe "$tbl" "$pkq" || { FAILED=$((FAILED+1)); return 1; }
        fi
        [ "$DRY" = "1" ] && return 0
        fix_table "$@"; return $?
      fi
      err "$tbl: khóa chính trùng=$d, $ai=0/NULL=$z -> BỎ QUA (chạy với --force để ép sửa)"
      SKIPPED=$((SKIPPED+1)); return 1
    fi
  fi

  if [ -n "$ai" ] && { [ $need_ai = 1 ] || [ $need_pk = 1 ]; }; then
    local ctype; ctype=$(col_type "$tbl" "$ai")
    if [ -z "$ctype" ] || echo "$ctype" | grep -q "^ERROR"; then
      warn "$tbl: không thấy cột $ai -> bỏ qua"; SKIPPED=$((SKIPPED+1)); return 1
    fi
    clauses+=("MODIFY \`$ai\` $ctype NOT NULL AUTO_INCREMENT")
  fi
  if [ $need_pk = 1 ]; then
    clauses+=("ADD PRIMARY KEY ($(echo "$pk" | sed 's/[^,]\+/`&`/g'))")
  fi

  # --- Index thường / unique ---
  local IFS_OLD="$IFS"
  IFS=';' read -ra IDXS <<< "$idx"
  IFS="$IFS_OLD"
  local item
  for item in "${IDXS[@]}"; do
    [ -z "$item" ] && continue
    local type name cols
    type="${item%%:*}"; item="${item#*:}"
    name="${item%%:*}"; cols="${item#*:}"
    has_idx "$tbl" "$name" && continue

    if [ "$type" = "UNIQUE" ]; then
      local colq; colq=$(echo "$cols" | sed 's/[^,]\+/`&`/g')
      local d; d=$(dup_count "$tbl" "$colq")
      if [ "$d" != "0" ]; then
        warn "$tbl: có $d giá trị trùng ở ($cols) -> bỏ qua UNIQUE '$name'"
        continue
      fi
      clauses+=("ADD UNIQUE KEY \`$name\` ($(echo "$cols" | sed -E 's/([A-Za-z_]+)(\([0-9]+\))?/`\1`\2/g'))")
    else
      clauses+=("ADD KEY \`$name\` ($(echo "$cols" | sed -E 's/([A-Za-z_]+)(\([0-9]+\))?/`\1`\2/g'))")
    fi
  done

  if [ ${#clauses[@]} -eq 0 ]; then
    ok "$tbl: đã đủ khóa/index, không cần sửa"
    return 0
  fi

  local sql="ALTER TABLE \`$tbl\` $(IFS=,; echo "${clauses[*]}")"
  if run_alter "$sql"; then
    ok "$tbl: đã thêm ${#clauses[@]} thay đổi"
    FIXED=$((FIXED+1))
  else
    FAILED=$((FAILED+1))
  fi
}

# ---------- Chạy ----------
for p in "${PREFIXES[@]}"; do
  echo
  echo "===== Prefix: $p ====="
  for spec in "${SPECS[@]}"; do
    case "$spec" in \#*) continue ;; esac
    IFS='|' read -r t pk ai idx <<< "$spec"
    if [ "$REPAIR" = "1" ]; then
      REPAIRED=0
      [ "$t" = "options" ] && { repair_options "${p}${t}" || { FAILED=$((FAILED+1)); continue; }; }
      [ "$t" = "posts" ]   && { repair_posts "${p}${t}"   || { FAILED=$((FAILED+1)); continue; }; }
      if [ "$DRY" = "1" ] && [ "$REPAIRED" = "1" ]; then
        echo "   (dry-run) ${p}${t}: sau bước sửa trên sẽ tiếp tục thêm khóa/index"
        continue
      fi
    fi
    fix_table "${p}${t}" "$pk" "$ai" "$idx"
  done
done

# ---------- Chế độ --force: quét toàn DB ----------
if [ "$FORCE" = "1" ]; then
  echo
  echo "===== FORCE: quét mọi bảng còn thiếu khóa chính ====="
  KNOWN=" "
  for p in "${PREFIXES[@]}"; do for spec in "${SPECS[@]}"; do case "$spec" in \#*) continue ;; esac; KNOWN="$KNOWN${p}${spec%%|*} "; done; done
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    case "$KNOWN" in *" $t "*) continue ;; esac
    force_generic "$t" || FAILED=$((FAILED+1))
  done < <(list_nopk)

  # Bảng đã có khóa chính "id" nhưng mất AUTO_INCREMENT
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    case "$t" in *wc_orders) continue ;; esac   # WooCommerce cố ý không dùng AUTO_INCREMENT
    ctype=$(col_type "$t" id)
    run_alter "ALTER TABLE \`$t\` MODIFY \`id\` $ctype NOT NULL AUTO_INCREMENT" && { ok "$t: bổ sung AUTO_INCREMENT cho cột id"; FIXED=$((FIXED+1)); }
  done < <(q "SELECT s.TABLE_NAME FROM information_schema.STATISTICS s JOIN information_schema.COLUMNS c ON c.TABLE_SCHEMA=s.TABLE_SCHEMA AND c.TABLE_NAME=s.TABLE_NAME AND c.COLUMN_NAME=s.COLUMN_NAME WHERE s.TABLE_SCHEMA='$DB' AND s.INDEX_NAME='PRIMARY' AND s.COLUMN_NAME='id' AND c.DATA_TYPE IN ('int','bigint','mediumint','smallint') AND c.EXTRA NOT LIKE '%auto_increment%' AND s.TABLE_NAME IN (SELECT TABLE_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='$DB' AND INDEX_NAME='PRIMARY' GROUP BY TABLE_NAME HAVING COUNT(*)=1) AND s.TABLE_NAME NOT LIKE '%\\\\_broken\\\\_%'")
fi

# ---------- Kiểm tra cuối ----------
echo
echo "===== Bảng vẫn thiếu PRIMARY KEY ====="
EXTRA=$(list_nopk)
if [ -z "$EXTRA" ]; then
  ok "Không còn bảng nào thiếu khóa chính"
else
  echo "$EXTRA"
  [ "$FORCE" = "1" ] || warn "Chạy lại với --force để tự động ép sửa các bảng trên"
fi
BROKEN=$(q "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='$DB' AND TABLE_NAME LIKE '%\\\\_broken\\\\_%'")
[ -n "$BROKEN" ] && { echo; echo "Bảng cũ được giữ lại để rollback (xóa tay khi site ổn):"; echo "$BROKEN" | sed 's/^/   /'; }

echo
echo "Tổng kết: sửa $FIXED bảng, bỏ qua $SKIPPED bảng, lỗi $FAILED bảng."
[ "$DRY" = "1" ] && echo "Đây là dry-run, chưa có thay đổi nào được ghi vào database."
