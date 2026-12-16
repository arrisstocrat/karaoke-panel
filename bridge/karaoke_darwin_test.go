package app

import (
	"encoding/json"
	"github.com/S4YN3X/F_ckCensor/internal/ipc"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestKaraokeExport(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "cache")
	file := filepath.Join(dir, "playback.json")
	ts := time.UnixMilli(12345)
	err := writeKaraoke(dir, &ipc.NowPlaying{Title: "test", Artist: "artist", TrackID: "1", Artwork: "must-not-export", ArtistID: "also-not", Playing: true, PositionKnown: true, PositionMs: 1500, DurationMs: 5000}, ts)
	if err != nil {
		t.Fatal(err)
	}
	b, e := os.ReadFile(file)
	if e != nil {
		t.Fatal(e)
	}
	var p karaokePlayback
	if json.Unmarshal(b, &p) != nil || p.Position != 1500 || p.Time != 12345 || !p.Playing || !p.Known || strings.Contains(string(b), "must-not-export") || strings.Contains(string(b), "also-not") {
		t.Fatalf("invalid projection")
	}
	fi, e := os.Stat(file)
	if e != nil || fi.Mode().Perm() != 0600 {
		t.Fatal("file not private")
	}
	if err = writeKaraoke(dir, nil, ts); err != nil {
		t.Fatal(err)
	}
	b, _ = os.ReadFile(file)
	p = karaokePlayback{}
	if json.Unmarshal(b, &p) != nil || p.Title != "" || p.Playing {
		t.Fatal("clear failed")
	}
}
