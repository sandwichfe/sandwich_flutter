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
