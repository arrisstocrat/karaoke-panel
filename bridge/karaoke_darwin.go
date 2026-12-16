//go:build darwin

package app

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/S4YN3X/F_ckCensor/internal/ipc"
)

type karaokePlayback struct {
	Title    string `json:"title"`
	Artist   string `json:"artist"`
	Album    string `json:"album,omitempty"`
	TrackID  string `json:"trackId"`
	Playing  bool   `json:"playing"`
	Known    bool   `json:"positionKnown"`
	Duration int64  `json:"durationMs"`
	Position int64  `json:"positionMs"`
	Time     int64  `json:"atUnixMs"`
}

var karaokeWriteMu sync.Mutex

func exportKaraoke(now *ipc.NowPlaying) {
	cache, err := os.UserCacheDir()
	if err != nil {
		return
	}
	karaokeWriteMu.Lock()
	defer karaokeWriteMu.Unlock()
	_ = writeKaraoke(filepath.Join(cache, "local.ivan.karaokepanel"), now, time.Now())
}

func writeKaraoke(dir string, now *ipc.NowPlaying, at time.Time) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	fi, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if !fi.IsDir() || fi.Mode().Perm()&0077 != 0 {
		return os.ErrPermission
	}
	path := filepath.Join(dir, "playback.json")
	state := karaokePlayback{Time: at.UnixMilli()}
	if now != nil && len(now.Title) < 1024 && len(now.Artist) < 1024 && len(now.Album) < 1024 && len(now.TrackID) < 256 {
		state = karaokePlayback{Title: now.Title, Artist: now.Artist, Album: now.Album, TrackID: now.TrackID, Playing: now.Playing, Known: now.PositionKnown, Duration: now.DurationMs, Position: now.PositionMs, Time: at.UnixMilli()}
	}
	file, err := os.CreateTemp(dir, ".playback-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if err = json.NewEncoder(file).Encode(state); err != nil {
		file.Close()
		return err
	}
	if err = file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
