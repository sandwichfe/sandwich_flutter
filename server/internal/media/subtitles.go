package media

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"embyx/internal/dto"
)

// ErrNoSourceFile 表示条目没有本地源文件（演员、合集等），没有字幕可刷新。
var ErrNoSourceFile = errors.New("条目没有本地源文件")

// 支持的外挂文本字幕扩展名。图形字幕（PGS / VobSub）无法直接按文本挂载，不在此列。
var subtitleExtensions = map[string]bool{
	".srt": true,
	".ass": true,
	".ssa": true,
	".vtt": true,
}

// SubtitleFile 是扫描时按视频文件名匹配到的同目录外挂字幕。
type SubtitleFile struct {
	Path     string
	Format   string
	Language string
	Title    string
}

type subtitleLanguage struct {
	Code  string
	Label string
}

// 文件名里的语言标记 → (语言代码, 展示名称)。覆盖常见中英文别名，比较前统一转小写。
var subtitleLanguages = map[string]subtitleLanguage{
	"zh": {"chi", "中文"}, "chi": {"chi", "中文"}, "zho": {"chi", "中文"},
	"chinese": {"chi", "中文"}, "cn": {"chi", "中文"}, "中文": {"chi", "中文"},
	"中字":    {"chi", "中文"},
	"zh-cn": {"chi", "简体中文"}, "zh-hans": {"chi", "简体中文"}, "zh-sg": {"chi", "简体中文"},
	"chs": {"chi", "简体中文"}, "sc": {"chi", "简体中文"}, "gb": {"chi", "简体中文"},
	"简体": {"chi", "简体中文"}, "简体中文": {"chi", "简体中文"}, "简中": {"chi", "简体中文"},
	"zh-tw": {"chi", "繁体中文"}, "zh-hk": {"chi", "繁体中文"}, "zh-hant": {"chi", "繁体中文"},
	"cht": {"chi", "繁体中文"}, "tc": {"chi", "繁体中文"}, "big5": {"chi", "繁体中文"},
	"繁体": {"chi", "繁体中文"}, "繁体中文": {"chi", "繁体中文"}, "繁中": {"chi", "繁体中文"},
	"en": {"eng", "英文"}, "eng": {"eng", "英文"}, "english": {"eng", "英文"}, "英文": {"eng", "英文"},
	"ja": {"jpn", "日文"}, "jpn": {"jpn", "日文"}, "jp": {"jpn", "日文"}, "japanese": {"jpn", "日文"},
	"日文": {"jpn", "日文"}, "日语": {"jpn", "日文"}, "日本語": {"jpn", "日文"},
	"ko": {"kor", "韩文"}, "kor": {"kor", "韩文"}, "kr": {"kor", "韩文"}, "korean": {"kor", "韩文"},
	"韩文": {"kor", "韩文"}, "韩语": {"kor", "韩文"}, "한국어": {"kor", "韩文"},
	"fr": {"fre", "法文"}, "fre": {"fre", "法文"}, "fra": {"fre", "法文"}, "french": {"fre", "法文"},
	"法文": {"fre", "法文"}, "法语": {"fre", "法文"},
	"de": {"ger", "德文"}, "ger": {"ger", "德文"}, "deu": {"ger", "德文"}, "german": {"ger", "德文"},
	"德文": {"ger", "德文"}, "德语": {"ger", "德文"},
	"es": {"spa", "西班牙文"}, "spa": {"spa", "西班牙文"}, "spanish": {"spa", "西班牙文"},
	"西班牙文": {"spa", "西班牙文"}, "西班牙语": {"spa", "西班牙文"},
	"ru": {"rus", "俄文"}, "rus": {"rus", "俄文"}, "russian": {"rus", "俄文"},
	"俄文": {"rus", "俄文"}, "俄语": {"rus", "俄文"},
	"pt": {"por", "葡萄牙文"}, "por": {"por", "葡萄牙文"}, "portuguese": {"por", "葡萄牙文"},
	"it": {"ita", "意大利文"}, "ita": {"ita", "意大利文"}, "italian": {"ita", "意大利文"},
	"und": {"und", "外挂字幕"},
}

var subtitleFlags = map[string]string{
	"forced":  "强制",
	"sdh":     "SDH",
	"cc":      "CC",
	"default": "默认",
	"hi":      "听障",
}

// readSubtitleFiles 枚举目录下的字幕文件，按文件名自然排序，供同目录视频匹配。
func readSubtitleFiles(dir string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	paths := make([]string, 0, len(entries))
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		if !subtitleExtensions[strings.ToLower(filepath.Ext(entry.Name()))] {
			continue
		}
		paths = append(paths, filepath.Join(dir, entry.Name()))
	}
	sort.Slice(paths, func(i, j int) bool {
		return naturalLess(filepath.Base(paths[i]), filepath.Base(paths[j]))
	})
	return paths
}

// subtitlesFor 返回与视频同名的字幕：
// `Movie.srt`、`Movie.zh.srt`、`Movie.zh-CN.forced.srt`、`Movie-LLM 翻译.srt` 等。
// 统一转小写比较，并支持 . / - / _ / 空格作为视频名与后缀的分隔符；
// 同目录多部片时靠 "<视频名><分隔符>" 前缀隔离，不会误把 Movie2 的字幕挂到 Movie 上。
func (s *dirSnapshot) subtitlesFor(fileName string) []SubtitleFile {
	if s == nil || len(s.subtitles) == 0 {
		return nil
	}
	videoStem := strings.ToLower(strings.TrimSuffix(fileName, filepath.Ext(fileName)))
	result := make([]SubtitleFile, 0, len(s.subtitles))
	for _, path := range s.subtitles {
		base := filepath.Base(path)
		ext := filepath.Ext(base)
		baseStem := strings.TrimSuffix(base, ext)
		stem := strings.ToLower(baseStem)
		suffix := ""
		switch {
		case stem == videoStem:
		case hasVideoStemSeparator(stem, videoStem):
			// 保留原始大小写作为展示标题，如后缀里的 "LLM 大模型翻译"。
			suffix = baseStem[len(videoStem)+1:]
		default:
			continue
		}
		language, title := parseSubtitleSuffix(suffix)
		result = append(result, SubtitleFile{
			Path:     path,
			Format:   strings.ToLower(strings.TrimPrefix(ext, ".")),
			Language: language,
			Title:    title,
		})
	}
	return result
}

// hasVideoStemSeparator 判断字幕文件名是否以「视频名 + 分隔符」开头。
func hasVideoStemSeparator(stem, videoStem string) bool {
	if len(stem) <= len(videoStem) || !strings.HasPrefix(stem, videoStem) {
		return false
	}
	switch stem[len(videoStem)] {
	case '.', '-', '_', ' ':
		return true
	}
	return false
}

// parseSubtitleSuffix 解析文件名后缀里的语言与标记，如 "zh-cn.forced" → chi / 简体中文 强制。
func parseSubtitleSuffix(suffix string) (language, title string) {
	rawTokens := strings.Split(strings.TrimSpace(suffix), ".")
	langCode, langLabel := "", ""
	parts := make([]string, 0, 3)
	extras := make([]string, 0, 1)
	for _, raw := range rawTokens {
		original := strings.TrimSpace(raw)
		token := strings.TrimSpace(strings.ReplaceAll(strings.ToLower(original), "_", "-"))
		if token == "" {
			continue
		}
		if spec, ok := subtitleLanguages[token]; ok {
			if langCode == "" {
				langCode, langLabel = spec.Code, spec.Label
			}
			continue
		}
		if flag, ok := subtitleFlags[token]; ok {
			parts = append(parts, flag)
			continue
		}
		extras = append(extras, original)
	}
	if langCode == "" {
		langCode = "und"
	}
	if langLabel == "" {
		langLabel = "外挂字幕"
	}
	values := append([]string{langLabel}, parts...)
	values = append(values, extras...)
	return langCode, strings.Join(values, " ")
}

// buildExternalSubtitleStreams 把外挂字幕转成 MediaStreams，序号接在内嵌流之后避免冲突。
func buildExternalSubtitleStreams(files []SubtitleFile, existing []dto.MediaStreamInfo) []dto.MediaStreamInfo {
	if len(files) == 0 {
		return nil
	}
	maxIndex := -1
	for _, stream := range existing {
		if stream.Index > maxIndex {
			maxIndex = stream.Index
		}
	}
	streams := make([]dto.MediaStreamInfo, 0, len(files))
	for i, file := range files {
		title := file.Title
		if title == "" {
			title = "外挂字幕"
		}
		streams = append(streams, dto.MediaStreamInfo{
			Type:                 "Subtitle",
			Index:                maxIndex + 1 + i,
			Codec:                file.Format,
			Language:             file.Language,
			Title:                title,
			DisplayTitle:         title,
			IsDefault:            false,
			IsExternal:           true,
			IsTextSubtitleStream: true,
			Path:                 file.Path,
		})
	}
	return streams
}

// RefreshItemSubtitles 重新读取条目同目录的外挂字幕并写回媒体流，返回匹配到的字幕文件数。
// 只替换外挂字幕流，内嵌流与其它字段保持原样；指纹只更新字幕段，
// 后续全库扫描看到一致指纹就不会再对这个条目重复 ffprobe。
func (s *Scanner) RefreshItemSubtitles(ctx context.Context, itemID string) (int, error) {
	item, err := s.store.ItemForSubtitleRefresh(ctx, itemID)
	if err != nil {
		return 0, err
	}
	path := strings.TrimSpace(item.Path)
	if path == "" {
		return 0, ErrNoSourceFile
	}
	files := (&dirSnapshot{subtitles: readSubtitleFiles(filepath.Dir(path))}).
		subtitlesFor(filepath.Base(path))

	// 先剔除上次扫描写入的外挂字幕流，再按当前文件重建，避免旧字幕残留与序号叠加。
	embedded := make([]dto.MediaStreamInfo, 0, len(item.MediaStreams))
	for _, stream := range item.MediaStreams {
		if stream.IsExternal && strings.EqualFold(stream.Type, "Subtitle") {
			continue
		}
		embedded = append(embedded, stream)
	}
	streams := append(embedded, buildExternalSubtitleStreams(files, embedded)...)

	fingerprint := stripSubtitleFingerprint(item.Fingerprint) + subtitleFingerprint(files)
	if err := s.store.UpdateItemSubtitles(ctx, itemID, streams, fingerprint); err != nil {
		return 0, err
	}
	return len(files), nil
}

// stripSubtitleFingerprint 去掉指纹末尾的字幕摘要段，保留片源与艺术图段。
func stripSubtitleFingerprint(fingerprint string) string {
	if idx := strings.LastIndex(fingerprint, ":sub="); idx >= 0 {
		return fingerprint[:idx]
	}
	return fingerprint
}
