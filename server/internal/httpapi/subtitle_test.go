package httpapi

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"embyx/internal/dto"
	"embyx/internal/store"
)

func TestSubtitleRouteServesExternalStream(t *testing.T) {
	env := newTestEnv(t)
	dir := t.TempDir()
	subtitlePath := filepath.Join(dir, "Movie.zh.srt")
	content := "1\n00:00:01,000 --> 00:00:02,000\n你好\n"
	if err := os.WriteFile(subtitlePath, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

	item := &store.Item{
		ID: "sub1", LibraryID: "lib1", ParentID: "lib1", Type: "Movie",
		Name: "Movie", SortName: "Movie", Path: filepath.Join(dir, "Movie.mkv"),
		MediaStreams: []dto.MediaStreamInfo{
			{Type: "Video", Index: 0},
			{
				Type: "Subtitle", Index: 1, Codec: "srt", Language: "chi", Title: "简体中文",
				DisplayTitle: "简体中文", IsExternal: true, IsTextSubtitleStream: true,
				Path: subtitlePath,
			},
		},
	}
	if err := env.store.UpsertItem(context.Background(), item); err != nil {
		t.Fatalf("写入条目失败: %v", err)
	}

	recorder := doRequest(env.server, http.MethodGet,
		"/emby/Videos/sub1/sub1/Subtitles/1/Stream.srt", env.token, "")
	if recorder.Code != http.StatusOK {
		t.Fatalf("字幕接口状态码 = %d: %s", recorder.Code, recorder.Body.String())
	}
	if recorder.Body.String() != content {
		t.Errorf("字幕内容不符: %q", recorder.Body.String())
	}
	if !strings.Contains(recorder.Header().Get("Content-Type"), "subrip") {
		t.Errorf("Content-Type = %q", recorder.Header().Get("Content-Type"))
	}

	// 内嵌流与不存在的序号都不能被当成外挂字幕下载。
	for _, path := range []string{
		"/emby/Videos/sub1/sub1/Subtitles/0/Stream.srt",
		"/emby/Videos/sub1/sub1/Subtitles/9/Stream.srt",
	} {
		if rec := doRequest(env.server, http.MethodGet, path, env.token, ""); rec.Code != http.StatusNotFound {
			t.Errorf("%s 状态码 = %d，期望 404", path, rec.Code)
		}
	}
}

func TestRefreshItemRereadsSubtitles(t *testing.T) {
	env := newTestEnv(t)
	dir := t.TempDir()
	videoPath := filepath.Join(dir, "Movie.mkv")
	if err := os.WriteFile(videoPath, []byte("video"), 0o644); err != nil {
		t.Fatal(err)
	}
	// 旧外挂字幕文件已从磁盘删除，刷新后对应的流必须被清掉。
	stalePath := filepath.Join(dir, "Movie.gone.srt")
	for _, name := range []string{"Movie.zh.srt", "Movie.en.ass"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("1"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	item := &store.Item{
		ID: "sub3", LibraryID: "lib1", ParentID: "lib1", Type: "Movie",
		Name: "Movie", SortName: "Movie", Path: videoPath,
		Fingerprint: "100:200:ef=0",
		MediaStreams: []dto.MediaStreamInfo{
			{Type: "Video", Index: 0},
			{Type: "Audio", Index: 1},
			{
				Type: "Subtitle", Index: 2, Codec: "srt", Title: "旧字幕",
				IsExternal: true, IsTextSubtitleStream: true, Path: stalePath,
			},
		},
	}
	if err := env.store.UpsertItem(context.Background(), item); err != nil {
		t.Fatalf("写入条目失败: %v", err)
	}

	recorder := doRequest(env.server, http.MethodPost,
		"/emby/Items/sub3/Refresh?MetadataRefreshMode=Default", env.token, "")
	if recorder.Code != http.StatusOK {
		t.Fatalf("刷新条目状态码 = %d: %s", recorder.Code, recorder.Body.String())
	}
	if !strings.Contains(recorder.Body.String(), "2 个外挂字幕") {
		t.Errorf("刷新提示不符: %q", recorder.Body.String())
	}

	streams, err := env.store.ItemMediaStreams(context.Background(), "sub3")
	if err != nil {
		t.Fatalf("读取媒体流失败: %v", err)
	}
	// 内嵌流保持原样，旧外挂字幕被替换成当前目录匹配到的 2 条，序号接在保留的流之后。
	if len(streams) != 4 {
		t.Fatalf("媒体流数量 = %d: %+v", len(streams), streams)
	}
	if streams[0].Type != "Video" || streams[1].Type != "Audio" {
		t.Errorf("内嵌流不应被改动: %+v", streams[:2])
	}
	for i, want := range []struct {
		index int
		codec string
	}{{2, "ass"}, {3, "srt"}} {
		stream := streams[2+i]
		if !stream.IsExternal || stream.Type != "Subtitle" || stream.Index != want.index || stream.Codec != want.codec {
			t.Errorf("第 %d 条外挂字幕流不符: %+v", i, stream)
		}
		if stream.Path == stalePath {
			t.Errorf("旧字幕不应残留: %+v", stream)
		}
	}

	fingerprint, _, err := env.store.ItemFingerprint(context.Background(), "sub3")
	if err != nil {
		t.Fatalf("读取指纹失败: %v", err)
	}
	if !strings.HasPrefix(fingerprint, "100:200:ef=0:sub=2:") {
		t.Errorf("指纹应保留原片源段并更新字幕段: %q", fingerprint)
	}

	// 不存在的条目（演员等）保持占位行为，不报错。
	if rec := doRequest(env.server, http.MethodPost, "/emby/Items/missing/Refresh", env.token, ""); rec.Code != http.StatusNoContent {
		t.Errorf("不存在条目状态码 = %d，期望 204", rec.Code)
	}
}

func TestPlaybackInfoReturnsExternalSubtitleDeliveryUrl(t *testing.T) {
	env := newTestEnv(t)
	item := &store.Item{
		ID: "sub2", LibraryID: "lib1", ParentID: "lib1", Type: "Movie",
		Name: "Movie", SortName: "Movie", Path: filepath.Join(t.TempDir(), "Movie.mkv"),
		MediaStreams: []dto.MediaStreamInfo{
			{Type: "Subtitle", Index: 1, Codec: "srt", IsExternal: true, IsTextSubtitleStream: true},
		},
	}
	if err := env.store.UpsertItem(context.Background(), item); err != nil {
		t.Fatalf("写入条目失败: %v", err)
	}

	recorder := doRequest(env.server, http.MethodPost,
		"/emby/Items/sub2/PlaybackInfo", env.token, `{"Id":"sub2"}`)
	if recorder.Code != http.StatusOK {
		t.Fatalf("PlaybackInfo 状态码 = %d: %s", recorder.Code, recorder.Body.String())
	}
	var response dto.PlaybackInfoResponse
	decodeBody(t, recorder, &response)
	if len(response.MediaSources) != 1 || len(response.MediaSources[0].MediaStreams) != 1 {
		t.Fatalf("PlaybackInfo 媒体流不符: %+v", response)
	}
	stream := response.MediaSources[0].MediaStreams[0]
	if stream.DeliveryURL != "/emby/Videos/sub2/sub2/Subtitles/1/Stream.srt" {
		t.Errorf("DeliveryUrl = %q", stream.DeliveryURL)
	}
}
