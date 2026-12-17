package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"strings"

	"embyx/internal/dto"
)

// Item 是 items 表的进程内形态，复杂字段用 dto 结构直存，减少层间转换。
type Item struct {
	ID        string
	LibraryID string
	ParentID  string

	Type     string
	Name     string
	SortName string
	Overview string

	ProductionYear  *int
	PremiereDate    string
	DateCreated     string
	CommunityRating *float64
	OfficialRating  string
	RunTimeTicks    int64
	Width           int
	Height          int

	Path      string
	Container string
	Size      int64
	Bitrate   int

	MediaStreams []dto.MediaStreamInfo
	Genres       []string
	Tags         []string
	Studios      []dto.NameIDPair
	People       []dto.PersonDto
	Chapters     []dto.ChapterInfo
	ProviderIDs  map[string]string
	ExternalURLs []dto.ExternalURL

	ImageTags      map[string]string
	BackdropTags   []string
	ScreenshotTags []string

	// Fingerprint 是片源 "size:mtime" 的组合，重复扫描时命中即可跳过 ffprobe。
	Fingerprint string
	// NFOMtime 是 NFO 文件的修改时间（纳秒），单独比对，改了 NFO 也要重新入库。
	NFOMtime int64

	// PartGroupKey / PartIndex 是扫描时从文件名推导的分片归属，不写进 items 表；
	// PartGroupKey 为空表示该文件不是分片，不参与分组。
	PartGroupKey string
	PartIndex    int
}

type UserData struct {
	IsFavorite            bool
	Played                bool
	PlaybackPositionTicks int64
	PlayCount             int
	LastPlayedDate        string
}

// ItemQuery 对应客户端 /Users/{id}/Items 的一批查询参数。
// GenreIDs / TagIDs 里放的是名称，StudioIDs 放的是 studio 的稳定 ID：
// 流派与标签在库里本来就是字符串，没有独立主键，用名称当下标最省事。
type ItemQuery struct {
	UserID string

	ItemIDs      []string
	ParentID     string
	IncludeTypes []string
	ExcludeIDs   []string
	SearchTerm   string
	Years        []int
	PersonIDs    []string
	GenreIDs     []string
	TagIDs       []string
	StudioIDs    []string
	FavoriteOnly bool
	// OnlyWatched 只看有观看记录的条目（继续观看列表已改为观看历史）。
	OnlyWatched bool
	IsPlayed    bool
	IsUnplayed  bool
	IsResumable bool
	// MinCommunityRating 为 nil 表示不按评分过滤。
	MinCommunityRating *float64

	SortBy     []string
	SortOrder  string
	StartIndex int
	Limit      int

	// Detail 为 true 时输出完整条目（含 People / Chapters / MediaSources）。
	// 列表默认走卡片形态：一屏 100 条 × 几十个演员和全部媒体流会让响应体膨胀几十倍。
	Detail bool
	// SkipTotal 为 true 时不执行 COUNT(*)，调用方会丢弃 total 的场景（如 Latest）可省一次全表统计。
	SkipTotal bool
}

type rowScanner interface {
	Scan(dest ...any) error
}

const itemColumns = `i.id, i.library_id, i.parent_id, i.type, i.name, i.sort_name, i.overview,
	i.production_year, i.premiere_date, i.date_created, i.community_rating, i.official_rating,
	i.run_time_ticks, i.width, i.height, i.path, i.container, i.size, i.bitrate,
	i.media_streams, i.genres, i.tags, i.studios, i.people, i.chapters,
	i.provider_ids, i.external_urls, i.image_tags, i.backdrop_tags, i.screenshot_tags,
	i.fingerprint, i.nfo_mtime`

const userDataColumns = `COALESCE(ud.is_favorite, 0), COALESCE(ud.played, 0),
	COALESCE(ud.playback_position_ticks, 0), COALESCE(ud.play_count, 0),
	COALESCE(ud.last_played_date, '')`

func (s *Store) QueryItems(ctx context.Context, q ItemQuery) ([]dto.BaseItemDto, int, error) {
	where := []string{"1 = 1"}
	args := []any{q.UserID}

	if len(q.ItemIDs) > 0 {
		where = append(where, "i.id IN ("+placeholders(len(q.ItemIDs))+")")
		args = append(args, toAny(q.ItemIDs)...)
	}
	if len(q.ExcludeIDs) > 0 {
		where = append(where, "i.id NOT IN ("+placeholders(len(q.ExcludeIDs))+")")
		args = append(args, toAny(q.ExcludeIDs)...)
	}
	if q.ParentID != "" {
		// 兼容早期数据：老条目的 parent_id 为空，只有 library_id，这里一并命中。
		where = append(where, "(i.parent_id = ? OR i.library_id = ?)")
		args = append(args, q.ParentID, q.ParentID)
	}
	if len(q.IncludeTypes) > 0 {
		where = append(where, "i.type IN ("+placeholders(len(q.IncludeTypes))+")")
		args = append(args, toAny(q.IncludeTypes)...)
	}
	if term := strings.TrimSpace(q.SearchTerm); term != "" {
		like := "%" + term + "%"
		where = append(where, "(i.name LIKE ? OR i.sort_name LIKE ? OR i.overview LIKE ?)")
		args = append(args, like, like, like)
	}
	if len(q.Years) > 0 {
		where = append(where, "i.production_year IN ("+placeholders(len(q.Years))+")")
		args = append(args, toAny(q.Years)...)
	}
	// 人物走 item_people 关联表；同一个人的多条关联（导演 + 编剧）由 EXISTS 天然去重。
	for _, personID := range q.PersonIDs {
		where = append(where, "EXISTS (SELECT 1 FROM item_people ip WHERE ip.item_id = i.id AND ip.person_id = ?)")
		args = append(args, personID)
	}
	if len(q.GenreIDs) > 0 {
		where = append(where, "EXISTS (SELECT 1 FROM json_each(i.genres) je WHERE je.value IN ("+placeholders(len(q.GenreIDs))+"))")
		args = append(args, toAny(q.GenreIDs)...)
	}
	if len(q.TagIDs) > 0 {
		where = append(where, "EXISTS (SELECT 1 FROM json_each(i.tags) je WHERE je.value IN ("+placeholders(len(q.TagIDs))+"))")
		args = append(args, toAny(q.TagIDs)...)
	}
	if len(q.StudioIDs) > 0 {
		where = append(where, "EXISTS (SELECT 1 FROM json_each(i.studios) je WHERE json_extract(je.value, '$.Id') IN ("+placeholders(len(q.StudioIDs))+"))")
		args = append(args, toAny(q.StudioIDs)...)
	}
	if q.MinCommunityRating != nil {
		where = append(where, "COALESCE(i.community_rating, 0) >= ?")
		args = append(args, *q.MinCommunityRating)
	}
	if q.FavoriteOnly {
		where = append(where, "COALESCE(ud.is_favorite, 0) = 1")
	}
	if q.OnlyWatched {
		// 观看历史：只要播放过就算，看过或没看完都保留。
		where = append(where, "COALESCE(ud.last_played_date, '') <> ''")
	}
	if q.IsPlayed {
		where = append(where, "COALESCE(ud.played, 0) = 1")
	}
	if q.IsUnplayed {
		where = append(where, "COALESCE(ud.played, 0) = 0")
	}
	if q.IsResumable {
		where = append(where, "COALESCE(ud.playback_position_ticks, 0) > 0 AND COALESCE(ud.played, 0) = 0")
	}

	whereSQL := strings.Join(where, " AND ")
	fromSQL := ` FROM items i LEFT JOIN user_data ud ON ud.item_id = i.id AND ud.user_id = ?`

	var total int
	if !q.SkipTotal {
		countSQL := "SELECT COUNT(*)" + fromSQL + " WHERE " + whereSQL
		if err := s.db.QueryRowContext(ctx, countSQL, args...).Scan(&total); err != nil {
			return nil, 0, fmt.Errorf("统计条目失败: %w", err)
		}
	}

	// 随机抽样每次请求都重新洗牌，默认只给一页，避免拉了整库却只用到几十条。
	random := usesRandomSort(q.SortBy)
	limit := q.Limit
	if limit <= 0 {
		limit = 100
		if random {
			limit = RandomSampleSize
		}
	}
	if limit > 500 {
		limit = 500
	}
	offset := q.StartIndex
	if offset < 0 {
		offset = 0
	}
	if random {
		// 随机排序下“第 N 页”每次都是另一批条目，偏移没有意义，固定取首页。
		offset = 0
	}

	listArgs := append(append([]any{}, args...), limit, offset)
	listSQL := "SELECT " + itemColumns + ", " + userDataColumns + fromSQL +
		" WHERE " + whereSQL + " ORDER BY " + buildOrderBy(q.SortBy, q.SortOrder) + " LIMIT ? OFFSET ?"

	rows, err := s.db.QueryContext(ctx, listSQL, listArgs...)
	if err != nil {
		return nil, 0, fmt.Errorf("查询条目失败: %w", err)
	}
	defer rows.Close()

	items := make([]dto.BaseItemDto, 0, limit)
	for rows.Next() {
		item, data, err := scanItemRow(rows)
		if err != nil {
			return nil, 0, err
		}
		items = append(items, item.ToDto(data, q.Detail))
	}
	return items, total, rows.Err()
}

// RandomSampleSize 是随机播放的默认取样条数：客户端点一次只换一小批，
// 不必把整库都传回去。
const RandomSampleSize = 50

// usesRandomSort 判断本次查询是否走服务端随机抽样（SortBy=Random）。
func usesRandomSort(sortBy []string) bool {
	for _, name := range sortBy {
		if name == "Random" {
			return true
		}
	}
	return false
}

func buildOrderBy(sortBy []string, sortOrder string) string {
	direction := "ASC"
	if strings.EqualFold(sortOrder, "Descending") {
		direction = "DESC"
	}
	columns := map[string]string{
		"SortName":        "i.sort_name",
		"DateCreated":     "i.date_created",
		"PremiereDate":    "i.premiere_date",
		"CommunityRating": "COALESCE(i.community_rating, 0)",
		"Runtime":         "i.run_time_ticks",
		"Height":          "i.height",
		"ProductionYear":  "COALESCE(i.production_year, 0)",
		"DatePlayed":      "COALESCE(ud.last_played_date, '')",
		"Random":          "RANDOM()",
	}

	parts := make([]string, 0, len(sortBy)+1)
	for _, name := range sortBy {
		column, ok := columns[name]
		if !ok {
			continue
		}
		if column == "RANDOM()" {
			parts = append(parts, column)
			continue
		}
		parts = append(parts, column+" "+direction)
	}
	if len(parts) == 0 {
		parts = append(parts, "i.sort_name ASC")
	}
	// 追加主键保证分页结果稳定。
	parts = append(parts, "i.id ASC")
	return strings.Join(parts, ", ")
}

func (s *Store) GetItem(ctx context.Context, userID, itemID string) (*dto.BaseItemDto, error) {
	query := "SELECT " + itemColumns + ", " + userDataColumns +
		` FROM items i LEFT JOIN user_data ud ON ud.item_id = i.id AND ud.user_id = ? WHERE i.id = ?`
	item, data, err := scanItemRow(s.db.QueryRowContext(ctx, query, userID, itemID))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	// 详情接口是编辑弹窗与详情页的唯一数据源，必须带齐全部字段。
	result := item.ToDto(data, true)
	// 演职人员以 persons 主表为准：条目里的 people JSON 只是入库时的快照，
	// 演员改名或换头像后，所有关联影片的详情页都应立刻反映最新信息。
	people, err := s.ItemPeople(ctx, itemID)
	if err != nil {
		return nil, err
	}
	if len(people) > 0 {
		result.People = people
	}
	// 分片序号与总数一并返回：详情页不必等兄弟接口就能画出 `1/2` 徽标。
	if err := s.fillPartInfo(ctx, &result); err != nil {
		return nil, err
	}
	return &result, nil
}

// SimilarItems 以流派重合度做最简推荐，后续可替换为标签/向量召回。
func (s *Store) SimilarItems(ctx context.Context, userID, itemID string, limit int) ([]dto.BaseItemDto, error) {
	target, err := s.getRawItem(ctx, itemID)
	if err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 18
	}

	where := []string{"i.id <> ?", "i.type IN ('Movie','Series','Video')"}
	args := []any{userID, itemID}
	if len(target.Genres) > 0 {
		clauses := make([]string, 0, len(target.Genres))
		for _, genre := range target.Genres {
			clauses = append(clauses, "i.genres LIKE ?")
			args = append(args, `%"`+genre+`"%`)
		}
		where = append(where, "("+strings.Join(clauses, " OR ")+")")
	}

	query := "SELECT " + itemColumns + ", " + userDataColumns +
		` FROM items i LEFT JOIN user_data ud ON ud.item_id = i.id AND ud.user_id = ?
		 WHERE ` + strings.Join(where, " AND ") +
		" ORDER BY COALESCE(i.community_rating, 0) DESC, i.sort_name ASC LIMIT ?"
	args = append(args, limit)

	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, fmt.Errorf("查询相似条目失败: %w", err)
	}
	defer rows.Close()

	items := make([]dto.BaseItemDto, 0, limit)
	for rows.Next() {
		item, data, err := scanItemRow(rows)
		if err != nil {
			return nil, err
		}
		// 相似推荐只用于卡片，不需要演员与章节。
		items = append(items, item.ToDto(data, false))
	}
	return items, rows.Err()
}

// getRawItem 只读条目自身的列，不 JOIN user_data。
// 相似推荐这类纯内容场景不需要用户数据，没必要为了凑列数去关联一个空用户。
func (s *Store) getRawItem(ctx context.Context, itemID string) (*Item, error) {
	var item Item
	var raws itemRaws
	err := s.db.QueryRowContext(ctx,
		"SELECT "+itemColumns+` FROM items i WHERE i.id = ?`, itemID,
	).Scan(item.scanDest(&raws)...)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	raws.decode(&item)
	return &item, nil
}

// ItemScanState 是重复扫描时判断"能不能跳过 ffprobe"所需的最小信息。
type ItemScanState struct {
	LibraryID   string
	Path        string
	Fingerprint string
	NFOMtime    int64
}

// ScanStates 一次性读出全部条目的指纹与路径，供扫描开始时建内存索引。
// 逐个文件查 ItemFingerprint 的话，1 万条目就是 1 万次单行查询。
func (s *Store) ScanStates(ctx context.Context) (map[string]ItemScanState, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, library_id, path, fingerprint, nfo_mtime FROM items`)
	if err != nil {
		return nil, fmt.Errorf("读取条目扫描状态失败: %w", err)
	}
	defer rows.Close()

	states := make(map[string]ItemScanState, 1024)
	for rows.Next() {
		var (
			id    string
			state ItemScanState
		)
		if err := rows.Scan(&id, &state.LibraryID, &state.Path, &state.Fingerprint, &state.NFOMtime); err != nil {
			return nil, err
		}
		states[id] = state
	}
	return states, rows.Err()
}

// ItemFingerprint 读取已入库条目的扫描指纹与 NFO 修改时间。
// 未入库时返回 ErrNotFound，调用方据此走完整的探测流程。
func (s *Store) ItemFingerprint(ctx context.Context, itemID string) (string, int64, error) {
	var (
		fingerprint string
		nfoMtime    int64
	)
	err := s.db.QueryRowContext(ctx,
		`SELECT fingerprint, nfo_mtime FROM items WHERE id = ?`, itemID).Scan(&fingerprint, &nfoMtime)
	if errors.Is(err, sql.ErrNoRows) {
		return "", 0, ErrNotFound
	}
	return fingerprint, nfoMtime, err
}

// UpdateItemLocation 只更新路径与库归属。
// 片源被移动但内容没变时用它纠正路径，播放进度与收藏都保留在原条目上。
func (s *Store) UpdateItemLocation(ctx context.Context, itemID, libraryID, path string) error {
	if _, err := s.db.ExecContext(ctx,
		`UPDATE items SET library_id = ?, parent_id = ?, path = ? WHERE id = ?`,
		libraryID, libraryID, path, itemID); err != nil {
		return fmt.Errorf("更新条目路径失败: %w", err)
	}
	return nil
}

// 插入列顺序与 UpsertItem 的参数顺序严格一致；占位符动态生成，避免手数出错。
var itemInsertColumns = []string{
	"id", "library_id", "parent_id", "type", "name", "sort_name", "overview",
	"production_year", "premiere_date", "date_created", "community_rating", "official_rating",
	"run_time_ticks", "width", "height", "path", "container", "size", "bitrate",
	"media_streams", "genres", "tags", "studios", "people", "chapters",
	"provider_ids", "external_urls", "image_tags", "backdrop_tags", "screenshot_tags",
	"fingerprint", "nfo_mtime",
}

var upsertItemSQL = "INSERT INTO items (" + strings.Join(itemInsertColumns, ", ") +
	") VALUES (" + placeholders(len(itemInsertColumns)) + `)
ON CONFLICT(id) DO UPDATE SET
	library_id = excluded.library_id, parent_id = excluded.parent_id,
	type = excluded.type, name = excluded.name, sort_name = excluded.sort_name,
	overview = excluded.overview, production_year = excluded.production_year,
	premiere_date = excluded.premiere_date,
	-- date_created 是"首次入库时间"：重复扫描保留原值，否则每次扫描都会把它刷成当前时间。
	date_created = CASE WHEN items.date_created <> '' THEN items.date_created ELSE excluded.date_created END,
	community_rating = excluded.community_rating, official_rating = excluded.official_rating,
	run_time_ticks = excluded.run_time_ticks, width = excluded.width, height = excluded.height,
	path = excluded.path, container = excluded.container, size = excluded.size,
	bitrate = excluded.bitrate, media_streams = excluded.media_streams,
	genres = excluded.genres, tags = excluded.tags, studios = excluded.studios,
	people = excluded.people, chapters = excluded.chapters,
	provider_ids = excluded.provider_ids, external_urls = excluded.external_urls,
	image_tags = excluded.image_tags, backdrop_tags = excluded.backdrop_tags,
	screenshot_tags = excluded.screenshot_tags,
	fingerprint = excluded.fingerprint, nfo_mtime = excluded.nfo_mtime`

func (s *Store) UpsertItem(ctx context.Context, item *Item) error {
	if item.ImageTags == nil {
		item.ImageTags = map[string]string{}
	}
	if item.ProviderIDs == nil {
		item.ProviderIDs = map[string]string{}
	}

	// 条目与人物关联必须同进同出：中途失败时留下孤立的 item_people 行，
	// 人物列表的条目数就会和实际不一致。
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, upsertItemSQL,
		item.ID, item.LibraryID, item.ParentID, item.Type, item.Name, item.SortName, item.Overview,
		item.ProductionYear, item.PremiereDate, item.DateCreated, item.CommunityRating, item.OfficialRating,
		item.RunTimeTicks, item.Width, item.Height, item.Path, item.Container, item.Size, item.Bitrate,
		marshalJSON(item.MediaStreams), marshalJSON(item.Genres), marshalJSON(item.Tags),
		marshalJSON(item.Studios), marshalJSON(item.People), marshalJSON(item.Chapters),
		marshalJSON(item.ProviderIDs), marshalJSON(item.ExternalURLs), marshalJSON(item.ImageTags),
		marshalJSON(item.BackdropTags), marshalJSON(item.ScreenshotTags),
		item.Fingerprint, item.NFOMtime,
	); err != nil {
		return fmt.Errorf("写入条目失败: %w", err)
	}

	// 演员拆表：persons 是演员主表，item_people 是演员×条目关联，people JSON 只是入库快照。
	if err := syncItemPeople(ctx, tx, item.ID, item.People); err != nil {
		return err
	}
	// 分片归属是扫描的旁路产物：写失败只记日志，不能让文件入库失败。
	if err := upsertItemGroup(ctx, tx, item); err != nil {
		log.Printf("写入分片归属失败 item=%s: %v", item.ID, err)
	}
	return tx.Commit()
}

// UpdateItemMetadata 只覆盖编辑弹窗会修改的字段，其余保持原值。
func (s *Store) UpdateItemMetadata(ctx context.Context, itemID string, payload map[string]any) error {
	sets := make([]string, 0, 8)
	args := make([]any, 0, 10)

	setString := func(column, key string) {
		value, ok := payload[key].(string)
		if !ok {
			return
		}
		sets = append(sets, column+" = ?")
		args = append(args, value)
	}

	setString("name", "Name")
	setString("sort_name", "SortName")
	setString("overview", "Overview")
	setString("official_rating", "OfficialRating")
	setString("premiere_date", "PremiereDate")

	if year, ok := toInt(payload["ProductionYear"]); ok {
		sets = append(sets, "production_year = ?")
		args = append(args, year)
	}
	if rating, ok := toFloat(payload["CommunityRating"]); ok {
		sets = append(sets, "community_rating = ?")
		args = append(args, rating)
	}
	if genres, ok := toStrings(payload["Genres"]); ok {
		sets = append(sets, "genres = ?")
		args = append(args, marshalJSON(genres))
	}
	if tags, ok := toStrings(payload["Tags"]); ok {
		sets = append(sets, "tags = ?")
		args = append(args, marshalJSON(tags))
	}
	if providerIDs, ok := payload["ProviderIds"].(map[string]any); ok {
		converted := make(map[string]string, len(providerIDs))
		for key, value := range providerIDs {
			converted[key] = fmt.Sprint(value)
		}
		sets = append(sets, "provider_ids = ?")
		args = append(args, marshalJSON(converted))
	}

	if len(sets) == 0 {
		return nil
	}
	args = append(args, itemID)
	_, err := s.db.ExecContext(ctx, "UPDATE items SET "+strings.Join(sets, ", ")+" WHERE id = ?", args...)
	if err != nil {
		return fmt.Errorf("更新元数据失败: %w", err)
	}
	return nil
}

// LibraryVideoItem 是缩略图预生成任务需要的最小条目信息。
type LibraryVideoItem struct {
	ID           string
	Name         string
	Path         string
	RunTimeTicks int64
}

// LibraryVideoItems 返回库内所有带文件路径的视频条目，供缩略图预生成任务遍历。
func (s *Store) LibraryVideoItems(ctx context.Context, libraryID string) ([]LibraryVideoItem, error) {
	rows, err := s.db.QueryContext(ctx,
		`SELECT id, name, path, run_time_ticks FROM items
		 WHERE (library_id = ? OR parent_id = ?)
		   AND type IN ('Movie', 'Video', 'Episode')
		   AND path <> ''
		 ORDER BY sort_name ASC, name ASC`, libraryID, libraryID)
	if err != nil {
		return nil, fmt.Errorf("查询媒体库条目失败: %w", err)
	}
	defer rows.Close()

	items := make([]LibraryVideoItem, 0, 64)
	for rows.Next() {
		var item LibraryVideoItem
		if err := rows.Scan(&item.ID, &item.Name, &item.Path, &item.RunTimeTicks); err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

// RecentLibraryItemIDs 按加入时间倒序返回库内视频条目的 ID，供媒体库拼图封面取材。
// 同一批导入的条目 date_created 完全相同，用 sort_name/name 兜底保证顺序稳定，
// 否则每次查询取到的"最近四部"可能顺序不同，拼图会反复重建。
func (s *Store) RecentLibraryItemIDs(ctx context.Context, libraryID string, limit int) ([]string, error) {
	if limit <= 0 {
		return nil, nil
	}
	rows, err := s.db.QueryContext(ctx,
		`SELECT id FROM items
		 WHERE (library_id = ? OR parent_id = ?)
		   AND type IN ('Movie', 'Video', 'Episode')
		 ORDER BY date_created DESC, sort_name ASC, name ASC
		 LIMIT ?`, libraryID, libraryID, limit)
	if err != nil {
		return nil, fmt.Errorf("查询媒体库最近条目失败: %w", err)
	}
	defer rows.Close()

	ids := make([]string, 0, limit)
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

// ItemSource 是生成封面需要的条目信息：源文件路径与时长。
type ItemSource struct {
	ID           string
	Name         string
	Type         string
	Path         string
	RunTimeTicks int64
}

func (s *Store) ItemSource(ctx context.Context, itemID string) (ItemSource, error) {
	var source ItemSource
	err := s.db.QueryRowContext(ctx,
		`SELECT id, name, type, path, run_time_ticks FROM items WHERE id = ?`, itemID,
	).Scan(&source.ID, &source.Name, &source.Type, &source.Path, &source.RunTimeTicks)
	if errors.Is(err, sql.ErrNoRows) {
		return source, ErrNotFound
	}
	return source, err
}

// ItemMediaStreams 读取条目的媒体流列表，供字幕下载接口校验外挂字幕序号与路径。
func (s *Store) ItemMediaStreams(ctx context.Context, itemID string) ([]dto.MediaStreamInfo, error) {
	var raw string
	err := s.db.QueryRowContext(ctx, `SELECT media_streams FROM items WHERE id = ?`, itemID).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	var streams []dto.MediaStreamInfo
	if err := json.Unmarshal([]byte(raw), &streams); err != nil {
		return nil, fmt.Errorf("解析媒体流失败: %w", err)
	}
	return streams, nil
}

// 条目刷新外挂字幕时需要的字段：源文件路径、旧指纹与现有媒体流。
type ItemSubtitleRefresh struct {
	Path         string
	Fingerprint  string
	MediaStreams []dto.MediaStreamInfo
}

// ItemForSubtitleRefresh 读取刷新外挂字幕所需的条目信息。
func (s *Store) ItemForSubtitleRefresh(ctx context.Context, itemID string) (ItemSubtitleRefresh, error) {
	var (
		info ItemSubtitleRefresh
		raw  string
	)
	err := s.db.QueryRowContext(ctx,
		`SELECT path, fingerprint, media_streams FROM items WHERE id = ?`, itemID,
	).Scan(&info.Path, &info.Fingerprint, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return ItemSubtitleRefresh{}, ErrNotFound
	}
	if err != nil {
		return ItemSubtitleRefresh{}, err
	}
	info.MediaStreams = parseMediaStreams(raw)
	return info, nil
}

// UpdateItemSubtitles 写回重新读取外挂字幕后重建的媒体流与指纹。
func (s *Store) UpdateItemSubtitles(ctx context.Context, itemID string, streams []dto.MediaStreamInfo, fingerprint string) error {
	if _, err := s.db.ExecContext(ctx,
		`UPDATE items SET media_streams = ?, fingerprint = ? WHERE id = ?`,
		marshalJSON(streams), fingerprint, itemID); err != nil {
		return fmt.Errorf("更新条目字幕失败: %w", err)
	}
	return nil
}

// ReplaceImageTag 无条件写入图片标记：一个槽位只有一张图，
// 换图后标记必须同步变化，否则客户端会一直命中旧缓存。
// 背景图固定替换第 0 张，其余序号的标记保留。
func (s *Store) ReplaceImageTag(ctx context.Context, itemID, imageType, tag string) error {
	if tag == "" {
		return nil
	}

	var imageTags, backdropTags string
	err := s.db.QueryRowContext(ctx,
		`SELECT image_tags, backdrop_tags FROM items WHERE id = ?`, itemID,
	).Scan(&imageTags, &backdropTags)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}

	if strings.EqualFold(imageType, "Backdrop") {
		var tags []string
		unmarshalJSON(backdropTags, &tags)
		if len(tags) == 0 {
			tags = []string{tag}
		} else {
			tags[0] = tag
		}
		return s.SetImageTags(ctx, itemID, "backdrop_tags", tags)
	}

	parsed := map[string]string{}
	unmarshalJSON(imageTags, &parsed)
	parsed[imageType] = tag
	return s.SetImageTags(ctx, itemID, "image_tags", parsed)
}

// SetImageTags 供图片上传/删除后刷新条目的图片标记。
func (s *Store) SetImageTags(ctx context.Context, itemID, column string, value any) error {
	allowed := map[string]bool{"image_tags": true, "backdrop_tags": true, "screenshot_tags": true}
	if !allowed[column] {
		return fmt.Errorf("不支持的图片列: %s", column)
	}
	_, err := s.db.ExecContext(ctx, "UPDATE items SET "+column+" = ? WHERE id = ?", marshalJSON(value), itemID)
	return err
}

// itemRaws 承接 items 表的 JSON 列与可空数值列，扫描后再还原成结构体字段。
type itemRaws struct {
	productionYear  sql.NullInt64
	communityRating sql.NullFloat64
	mediaStreams    string
	genres          string
	tags            string
	studios         string
	people          string
	chapters        string
	providerIDs     string
	externalURLs    string
	imageTags       string
	backdropTags    string
	screenshotTags  string
}

// scanDest 返回 itemColumns 对应的扫描目标，顺序必须与 itemColumns 严格一致。
// 拆出来是为了让"要不要带用户数据列"成为两个查询分支，而不是靠空用户 JOIN 凑列数。
func (item *Item) scanDest(raws *itemRaws) []any {
	return []any{
		&item.ID, &item.LibraryID, &item.ParentID, &item.Type, &item.Name, &item.SortName, &item.Overview,
		&raws.productionYear, &item.PremiereDate, &item.DateCreated, &raws.communityRating, &item.OfficialRating,
		&item.RunTimeTicks, &item.Width, &item.Height, &item.Path, &item.Container, &item.Size, &item.Bitrate,
		&raws.mediaStreams, &raws.genres, &raws.tags, &raws.studios, &raws.people, &raws.chapters,
		&raws.providerIDs, &raws.externalURLs, &raws.imageTags, &raws.backdropTags, &raws.screenshotTags,
		&item.Fingerprint, &item.NFOMtime,
	}
}

// decode 把 JSON 列与可空数值列还原成条目字段。
func (raws *itemRaws) decode(item *Item) {
	if raws.productionYear.Valid {
		year := int(raws.productionYear.Int64)
		item.ProductionYear = &year
	}
	if raws.communityRating.Valid {
		rating := raws.communityRating.Float64
		item.CommunityRating = &rating
	}

	unmarshalJSON(raws.mediaStreams, &item.MediaStreams)
	unmarshalJSON(raws.genres, &item.Genres)
	unmarshalJSON(raws.tags, &item.Tags)
	unmarshalJSON(raws.studios, &item.Studios)
	unmarshalJSON(raws.people, &item.People)
	unmarshalJSON(raws.chapters, &item.Chapters)
	unmarshalJSON(raws.providerIDs, &item.ProviderIDs)
	unmarshalJSON(raws.externalURLs, &item.ExternalURLs)
	unmarshalJSON(raws.imageTags, &item.ImageTags)
	unmarshalJSON(raws.backdropTags, &item.BackdropTags)
	unmarshalJSON(raws.screenshotTags, &item.ScreenshotTags)
}

func scanItemRow(scanner rowScanner) (*Item, *UserData, error) {
	var item Item
	var raws itemRaws
	var data UserData
	var isFavorite, played int

	dest := append(item.scanDest(&raws),
		&isFavorite, &played, &data.PlaybackPositionTicks, &data.PlayCount, &data.LastPlayedDate)
	if err := scanner.Scan(dest...); err != nil {
		return nil, nil, err
	}
	raws.decode(&item)

	data.IsFavorite = isFavorite != 0
	data.Played = played != 0
	return &item, &data, nil
}

// ToDto 把内部条目转成协议结构，字段名全部在 dto 包中定义。
//
// detail 为 false 时只输出卡片需要的字段：People（几十个演员）、Chapters、
// MediaSources（含全部 MediaStreams）只在详情接口有意义，
// 一屏 100 条带上它们会让 JSON 涨几十倍，客户端也要全量解析。
func (item *Item) ToDto(data *UserData, detail bool) dto.BaseItemDto {
	result := dto.BaseItemDto{
		ID:                  item.ID,
		Name:                item.Name,
		SortName:            item.SortName,
		Type:                item.Type,
		Overview:            item.Overview,
		ProductionYear:      item.ProductionYear,
		CommunityRating:     item.CommunityRating,
		OfficialRating:      item.OfficialRating,
		PremiereDate:        item.PremiereDate,
		DateCreated:         item.DateCreated,
		Path:                item.Path,
		Genres:              item.Genres,
		Tags:                item.Tags,
		Studios:             item.Studios,
		ProviderIDs:         item.ProviderIDs,
		ExternalURLs:        item.ExternalURLs,
		ImageTags:           item.ImageTags,
		BackdropImageTags:   item.BackdropTags,
		ScreenshotImageTags: item.ScreenshotTags,
		MediaSources:        []dto.MediaSourceInfo{},
	}
	if detail {
		result.People = item.People
		result.Chapters = item.Chapters
	}
	if item.RunTimeTicks > 0 {
		ticks := item.RunTimeTicks
		result.RunTimeTicks = &ticks
	}
	if item.Width > 0 {
		width := item.Width
		result.Width = &width
	}
	if item.Height > 0 {
		height := item.Height
		result.Height = &height
	}
	if tag, ok := item.ImageTags["Primary"]; ok && tag != "" {
		result.PrimaryImageTag = tag
	}
	if detail && item.Path != "" {
		result.MediaSources = []dto.MediaSourceInfo{item.ToMediaSource()}
	}
	if data != nil {
		result.UserData = &dto.UserItemDataDto{
			IsFavorite:            data.IsFavorite,
			Played:                data.Played,
			PlaybackPositionTicks: data.PlaybackPositionTicks,
			PlayCount:             data.PlayCount,
			LastPlayedDate:        data.LastPlayedDate,
		}
	}
	return result
}

// ToMediaSource 把单个文件描述成可直接 DirectPlay 的媒体源。
func (item *Item) ToMediaSource() dto.MediaSourceInfo {
	name := item.Name
	if ext := pathExt(item.Path); ext != "" {
		name = item.Name + " - " + strings.ToUpper(strings.TrimPrefix(ext, "."))
	}
	streams := make([]dto.MediaStreamInfo, len(item.MediaStreams))
	copy(streams, item.MediaStreams)
	for i := range streams {
		if !streams[i].IsExternal || !strings.EqualFold(streams[i].Type, "Subtitle") {
			continue
		}
		format := strings.ToLower(streams[i].Codec)
		if format == "" {
			format = "srt"
		}
		streams[i].DeliveryURL = fmt.Sprintf("/emby/Videos/%s/%s/Subtitles/%d/Stream.%s",
			item.ID, item.ID, streams[i].Index, format)
	}
	return dto.MediaSourceInfo{
		ID:                   item.ID,
		Name:                 name,
		Type:                 "Default",
		ItemID:               item.ID,
		Path:                 item.Path,
		Container:            item.Container,
		Size:                 item.Size,
		Bitrate:              item.Bitrate,
		RunTimeTicks:         item.RunTimeTicks,
		Protocol:             "File",
		IsRemote:             false,
		SupportsDirectPlay:   true,
		SupportsDirectStream: true,
		SupportsTranscoding:  false,
		MediaStreams:         streams,
	}
}

func pathExt(path string) string {
	index := strings.LastIndex(path, ".")
	if index < 0 {
		return ""
	}
	return path[index:]
}

func marshalJSON(value any) string {
	if value == nil {
		return "null"
	}
	raw, err := json.Marshal(value)
	if err != nil {
		return "null"
	}
	return string(raw)
}

func unmarshalJSON[T any](raw string, dst *T) {
	if raw == "" {
		return
	}
	_ = json.Unmarshal([]byte(raw), dst)
}

func toInt(value any) (int, bool) {
	switch typed := value.(type) {
	case float64:
		return int(typed), true
	case int:
		return typed, true
	case json.Number:
		parsed, err := typed.Int64()
		return int(parsed), err == nil
	}
	return 0, false
}

func toFloat(value any) (float64, bool) {
	switch typed := value.(type) {
	case float64:
		return typed, true
	case int:
		return float64(typed), true
	case json.Number:
		parsed, err := typed.Float64()
		return parsed, err == nil
	}
	return 0, false
}

func toStrings(value any) ([]string, bool) {
	list, ok := value.([]any)
	if !ok {
		if direct, ok := value.([]string); ok {
			return direct, true
		}
		return nil, false
	}
	out := make([]string, 0, len(list))
	for _, entry := range list {
		if text, ok := entry.(string); ok {
			out = append(out, text)
		}
	}
	return out, true
}
