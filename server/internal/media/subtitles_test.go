package media

import (
	"os"
	"path/filepath"
	"testing"

	"embyx/internal/dto"
)

func TestSubtitlesForMatchesSameDirectory(t *testing.T) {
	dir := t.TempDir()
	names := []string{
		"Movie.mkv",
		"Movie.srt",
		"Movie.zh-CN.srt",
		"Movie.en.forced.srt",
		"Movie.zh.ass",
		"Movie2.zh.srt",
		"Other.srt",
	}
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	snapshot := &dirSnapshot{subtitles: readSubtitleFiles(dir)}
	got := snapshot.subtitlesFor("Movie.mkv")
	if len(got) != 4 {
		t.Fatalf("应匹配 4 条同名字幕，实际 %d: %+v", len(got), got)
	}
	// readSubtitleFiles 按文件名自然排序：en → 无后缀 → zh-CN → zh.ass。
	wantTitles := []string{"英文 强制", "外挂字幕", "简体中文", "中文"}
	wantLangs := []string{"eng", "und", "chi", "chi"}
	for i := range wantTitles {
		if got[i].Title != wantTitles[i] || got[i].Language != wantLangs[i] {
			t.Errorf("第 %d 条字幕 = %q/%q，期望 %q/%q", i, got[i].Title, got[i].Language, wantTitles[i], wantLangs[i])
		}
	}
	if got[1].Format != "srt" || got[3].Format != "ass" {
		t.Errorf("字幕格式解析不符: %+v", got)
	}

	if other := snapshot.subtitlesFor("Movie2.mkv"); len(other) != 1 || other[0].Title != "中文" {
		t.Errorf("Movie2 应只匹配自己的字幕: %+v", other)
	}
}

func TestSubtitlesForMatchesHyphenTitleSuffix(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{
		"169bbs.com@SNOS-131_[4K].mkv",
		"169bbs.com@SNOS-131_[4K].srt",
		"169bbs.com@SNOS-131_[4K]-LLM 大模型翻译.srt",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	snapshot := &dirSnapshot{subtitles: readSubtitleFiles(dir)}
	got := snapshot.subtitlesFor("169bbs.com@SNOS-131_[4K].mkv")
	if len(got) != 2 {
		t.Fatalf("应匹配 2 条字幕，实际 %d: %+v", len(got), got)
	}
	titles := map[string]bool{}
	for _, file := range got {
		titles[file.Title] = true
	}
	for _, want := range []string{"外挂字幕", "外挂字幕 LLM 大模型翻译"} {
		if !titles[want] {
			t.Errorf("缺少字幕 %q，实际 %+v", want, got)
		}
	}
}

func TestBuildExternalSubtitleStreamsIndexesAfterEmbedded(t *testing.T) {
	existing := []dto.MediaStreamInfo{
		{Type: "Video", Index: 0},
		{Type: "Audio", Index: 1},
		{Type: "Subtitle", Index: 2},
	}
	files := []SubtitleFile{
		{Path: `D:\media\Movie.zh.srt`, Format: "srt", Language: "chi", Title: "简体中文"},
		{Path: `D:\media\Movie.en.ass`, Format: "ass", Language: "eng", Title: "英文"},
	}
	streams := buildExternalSubtitleStreams(files, existing)
	if len(streams) != 2 {
		t.Fatalf("外挂字幕流数量 = %d", len(streams))
	}
	if streams[0].Index != 3 || streams[1].Index != 4 {
		t.Errorf("序号应接在内嵌流之后: %+v", streams)
	}
	if !streams[0].IsExternal || !streams[0].IsTextSubtitleStream || streams[0].Type != "Subtitle" {
		t.Errorf("外挂字幕流标记不符: %+v", streams[0])
	}
}

func TestSubtitleFingerprintChangesWithFiles(t *testing.T) {
	dir := t.TempDir()
	srt := filepath.Join(dir, "Movie.zh.srt")
	if err := os.WriteFile(srt, []byte("1"), 0o644); err != nil {
		t.Fatal(err)
	}
	snapshot := &dirSnapshot{subtitles: readSubtitleFiles(dir)}
	first := subtitleFingerprint(snapshot.subtitlesFor("Movie.mkv"))
	if first == "" {
		t.Fatal("存在字幕时指纹不应为空")
	}
	// 修改字幕内容与时间后指纹必须变化，重新扫描才会重建媒体流。
	if err := os.WriteFile(srt, []byte("12345"), 0o644); err != nil {
		t.Fatal(err)
	}
	snapshot = &dirSnapshot{subtitles: readSubtitleFiles(dir)}
	second := subtitleFingerprint(snapshot.subtitlesFor("Movie.mkv"))
	if second == first {
		t.Errorf("字幕变化后指纹应变化: %q", first)
	}
}
