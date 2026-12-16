using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;
using Windows.Media.Control;

namespace Karaoke.Windows;

internal static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        if (args is ["--verify", var output])
        {
            try { Verify(output); }
            catch (Exception e) { File.WriteAllText(output, "FAIL: " + e.Message); Environment.ExitCode = 1; }
            return;
        }
        Application.Run(new Panel());
    }

    static void Verify(string output)
    {
        static void Check(bool result, string title) { if (!result) throw new InvalidOperationException(title); }
        var l = Lyrics.FromLrc("[offset:100]\n[00:02.00]<00:02.00>Огни <00:02.45>на <00:02.70>воде\n[00:04.00]Тихий берег");
        Check(l.Rows.Count == 2, "LRC rows");
        Check(l.At(2.07) == -1 && l.At(2.12) == 0 && l.At(4.12) == 1, "offset");
        Check(Math.Abs(l.Rows[0].Words[1].Start - 2.55) < .001, "word time");
        Check(Lyrics.FromLrc("[99:99.00]ошибка").Rows.Count == 0, "invalid LRC");
        var x = Lyrics.FromTtml("<tt><body><p begin='00:02.000' end='4s'><span begin='2s' end='2.4s'>Море </span><span begin='2400ms' end='3s'>огней</span></p></body></tt>");
        Check(x.Rows.Count == 1 && x.Rows[0].Words.Count == 2, "TTML");
        Check(Playback.Match("Spotify.exe", false) && Playback.Match("SpotifyAB.SpotifyMusic_xxx!Spotify", false) &&
              Playback.Match("ru.yandex.music", true) && !Playback.Match("Chrome", false), "session allowlist");
        Check(Helper.Digest() == Helper.Expected, "embedded upstream digest");
        using var panel = new Panel(true);
        panel.Show();
        Application.DoEvents();
        Check(panel.VerifyPlayerButtons(), "two direct player buttons");
        panel.PerformLayout();
        panel.Refresh();
        Application.DoEvents();
        using var bitmap = new Bitmap(panel.Width, panel.Height);
        panel.DrawToBitmap(bitmap, new Rectangle(0, 0, bitmap.Width, bitmap.Height));
        int ink=0;
        for (var y=125; y<Math.Min(bitmap.Height-80,540); y+=2)
            for(var px=26;px<Math.Min(bitmap.Width-20,500);px+=2)
            {
                var pixel=bitmap.GetPixel(px,y);
                if (pixel.R>115 && pixel.B>115 && pixel.G>115) ink++;
            }
        Check(ink>350,"visible lyric pixels");
        bitmap.Save(Path.ChangeExtension(output, ".png"));
        panel.Close();
        File.WriteAllText(output, "PASS: LRC; TTML; session selection; direct player buttons; fixture render; embedded F_ckCensor SHA-256");
    }
}

internal record Sample(string Title, string Artist, string Album, double Offset, double Length, bool Playing, DateTime At)
{
    internal string Key => string.Join("\u001f", Title, Artist, Album);
    internal double AtNow => Math.Clamp(Offset + (Playing ? Math.Clamp((DateTime.UtcNow - At).TotalSeconds, 0, 5) : 0), 0, Length > 0 ? Length : 24 * 3600);
}
internal record Word(string Text, double Start, double End);
internal record Lyric(string Text, double Start, List<Word> Words);
internal sealed class Lyrics(List<Lyric> rows, string plain = "", string? credit = null)
{
    internal List<Lyric> Rows { get; } = rows;
    internal string Plain { get; } = plain;
    internal string? Credit { get; } = credit;
    internal static Lyrics Empty => new([]);
    internal int At(double at) => Rows.FindLastIndex(r => r.Start <= at);

    static double Clock(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return double.NaN;
        raw = raw.Trim().Replace(',', '.');
        static bool Num(string val, out double n) => double.TryParse(val, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out n) && double.IsFinite(n) && n >= 0;
        if (raw.EndsWith("ms") && Num(raw[..^2], out var ms)) return ms / 1000;
        if (raw.EndsWith('s') && Num(raw[..^1], out var sec)) return sec;
        var a = raw.Split(':');
        if (a.Length is < 2 or > 3 || !Num(a[^1], out var s) || s >= 60 || !Num(a[^2], out var m) || (a.Length == 3 && m >= 60)) return double.NaN;
        return s + m * 60 + (a.Length == 3 && Num(a[0], out var h) ? h * 3600 : a.Length == 3 ? double.NaN : 0);
    }

    static bool Time(double value) => double.IsFinite(value) && value >= 0 && value <= 86400;

    internal static Lyrics FromLrc(string s)
    {
        if (s.Length > 800000) return Empty;
        var list = new List<Lyric>();
        var match = Regex.Match(s, @"(?im)^\[offset\s*:\s*([+-]?\d+)\]");
        var offset = match.Success && int.TryParse(match.Groups[1].Value, out var off) ? Math.Clamp(off, -15000, 15000) / 1000d : 0;
        foreach (var line in s.Split('\n').Take(1500))
        {
            var tags = Regex.Match(line, @"^(?:\[[^\]\r\n]{1,36}\])+");
            if (!tags.Success) continue;
            var raw = line[tags.Length..].Trim();
            if (raw.Length == 0 || raw.Length > 450) continue;
            var words = new List<Word>();
            foreach (Match word in Regex.Matches(raw, @"<([^<>]{1,32})>([^<]+)"))
            {
                var t = Clock(word.Groups[1].Value);
                if (Time(t) && word.Groups[2].Value.Trim().Length != 0)
                    words.Add(new Word(word.Groups[2].Value.Trim(), Math.Max(0, t + offset), 0));
            }
            for (int i = 0; i < words.Count; i++)
                words[i] = words[i] with { End = i + 1 < words.Count ? Math.Max(words[i].Start + .04, words[i+1].Start) : words[i].Start + .45 };
            var text = Regex.Replace(raw, @"<[^<>]{1,32}>", "").Trim();
            foreach (Match tag in Regex.Matches(tags.Value, @"\[([^\]]+)\]"))
            {
                var t = Clock(tag.Groups[1].Value);
                if (Time(t) && text.Length != 0)
                    list.Add(new Lyric(text, Math.Max(0, t + offset), words.Count > 0 && Math.Abs(words[0].Start - t - offset) < 1.0 ? words : []));
            }
        }
        return new Lyrics(list.OrderBy(r=>r.Start).DistinctBy(r=>r.Start).ToList());
    }

    internal static Lyrics FromTtml(string s)
    {
        if (s.Length > 800000) return Empty;
        using var reader = XmlReader.Create(new StringReader(s), new XmlReaderSettings { DtdProcessing=DtdProcessing.Prohibit, XmlResolver=null, MaxCharactersInDocument=800000 });
        var rows = new List<Lyric>();
        foreach (var p in XDocument.Load(reader).Descendants().Where(x=>x.Name.LocalName == "p").Take(1200))
        {
            var a = Clock(p.Attribute("begin")?.Value);
            if (!Time(a) || p.Value.Length > 450 || string.IsNullOrWhiteSpace(p.Value)) continue;
            var words = new List<Word>();
            foreach (var w in p.Elements().Where(x=>x.Name.LocalName == "span").Take(100))
            {
                var t = Clock(w.Attribute("begin")?.Value);
                var e = Clock(w.Attribute("end")?.Value);
                if (Time(t) && Time(e) && e > t && !string.IsNullOrWhiteSpace(w.Value)) words.Add(new Word(w.Value.Trim(), t, e));
            }
            rows.Add(new Lyric(p.Value.Trim(), a, words.OrderBy(w=>w.Start).ToList()));
        }
        return new Lyrics(rows.OrderBy(r=>r.Start).DistinctBy(r=>r.Start).ToList());
    }
}

internal static class Lookup
{
    static readonly HttpClient Net = new(new HttpClientHandler { UseCookies=false, AllowAutoRedirect=false, UseDefaultCredentials=false })
      { Timeout = TimeSpan.FromSeconds(5), MaxResponseContentBufferSize=1_000_000 };
    internal static string Norm(string? s) => Regex.Replace((s??"").Trim().ToLowerInvariant().Replace('ё','е'), @"[^\p{L}\p{Nd}]+", " ").Trim();
    static bool Equal(string? a, string? b) => Norm(a)==Norm(b);
    static string? Field(JsonElement root,string k) => root.ValueKind==JsonValueKind.Object && root.TryGetProperty(k,out var v) && v.ValueKind==JsonValueKind.String ? v.GetString() : null;
    static async Task<JsonDocument?> Request(string address, CancellationToken ct)
    {
        using var message=new HttpRequestMessage(HttpMethod.Get,address);
        message.Headers.UserAgent.ParseAdd("KaraokePanel-Windows/0.7.9");
        using var ret=await Net.SendAsync(message,ct);
        return ret.IsSuccessStatusCode ? JsonDocument.Parse(await ret.Content.ReadAsStringAsync(ct)) : null;
    }
    internal static async Task<Lyrics> Find(Sample track, CancellationToken ct)
    {
        var title=Uri.EscapeDataString(track.Title);
        var artist=Uri.EscapeDataString(track.Artist);
        var album=Uri.EscapeDataString(track.Album);
        var duration=(int)Math.Round(track.Length);
        if (duration is < 10 or > 7200 || title.Length > 1200 || artist.Length > 1200 || album.Length > 1200) return Lyrics.Empty;
        try
        {
            using var u=await Request($"https://unison.betterlyrics.org/lyrics?song={title}&artist={artist}&album={album}&duration={duration}",ct);
            if (u != null && u.RootElement.TryGetProperty("data",out var d) && Equal(Field(d,"song"), track.Title) &&
                Equal(Field(d,"artist"),track.Artist) && (track.Album.Length==0 || Equal(Field(d,"album"),track.Album)) &&
                Field(d,"format")=="ttml" && Field(d,"lyrics") is { } t)
            {
                var l=Lyrics.FromTtml(t);
                if (l.Rows.Count > 0 && l.Rows[^1].Start <= track.Length+1.2 && Field(d,"videoId") is { } id && Regex.IsMatch(id,@"^[A-Za-z0-9_-]{11}$"))
                    return new Lyrics(l.Rows,credit:"https://unison.betterlyrics.org/song/"+id);
            }
        }
        catch (Exception e) when (e is HttpRequestException or JsonException or XmlException or TaskCanceledException) { if (ct.IsCancellationRequested) return Lyrics.Empty; }
        try
        {
            using var l=await Request($"https://lrclib.net/api/get?track_name={title}&artist_name={artist}&album_name={album}&duration={duration}",ct);
            if (l is null) return Lyrics.Empty;
            var d=l.RootElement;
            if (!Equal(Field(d,"trackName"),track.Title) || !Equal(Field(d,"artistName"),track.Artist) ||
                (track.Album.Length>0 && !Equal(Field(d,"albumName"),track.Album)) || !d.TryGetProperty("duration",out var value) ||
                value.ValueKind != JsonValueKind.Number || !value.TryGetDouble(out var dt) || Math.Abs(dt-track.Length)>1.3) return Lyrics.Empty;
            if (Field(d,"syncedLyrics") is { } s) return Lyrics.FromLrc(s);
            return new Lyrics([],Field(d,"plainLyrics") ?? "");
        }
        catch (Exception e) when (e is HttpRequestException or JsonException or TaskCanceledException) { return Lyrics.Empty; }
    }
}

internal static class Playback
{
    internal static bool Match(string id,bool yandex) =>
        yandex ? id.Contains("yandex",StringComparison.OrdinalIgnoreCase) && id.Contains("music",StringComparison.OrdinalIgnoreCase)
               : id.Equals("Spotify.exe",StringComparison.OrdinalIgnoreCase) || id.Equals("Spotify",StringComparison.OrdinalIgnoreCase) || id.StartsWith("SpotifyAB.SpotifyMusic_",StringComparison.OrdinalIgnoreCase);
    internal static async Task<Sample?> Read(GlobalSystemMediaTransportControlsSession s)
    {
        var info=await s.TryGetMediaPropertiesAsync();
        if (string.IsNullOrWhiteSpace(info.Title)) return null;
        var pos=s.GetTimelineProperties();
        bool playing=s.GetPlaybackInfo().PlaybackStatus==GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
        double advance=playing ? Math.Clamp((DateTimeOffset.UtcNow-pos.LastUpdatedTime).TotalSeconds,0,Math.Max(1,pos.EndTime.TotalSeconds)) : 0;
        var length=pos.EndTime.TotalSeconds;
        return new Sample(info.Title,info.Artist ?? "",info.AlbumTitle ?? "",
            Math.Max(0,pos.Position.TotalSeconds+advance),Math.Max(0,length),playing,DateTime.UtcNow);
    }
}

internal static class Helper
{
    internal const string Expected="99eb6f691a04fc3e2edf882d18e777a92248fab88101a16012abf0c4554c4ae0";
    static Stream Resource(string name) => Assembly.GetExecutingAssembly().GetManifestResourceStream("Karaoke."+name) ?? throw new IOException("Помощник не найден в сборке.");
    internal static string Digest() { using var s=Resource("F_ckCensor.exe");return Convert.ToHexString(SHA256.HashData(s)).ToLowerInvariant(); }
    internal static void Open()
    {
        var dir=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"Karaoke","F_ckCensor-2.4.1");
        Directory.CreateDirectory(dir);
        var exe=Path.Combine(dir,"F_ckCensor.exe");
        var temp=Path.Combine(dir,Guid.NewGuid()+".tmp");
        static bool Valid(string path) {
            if (!File.Exists(path)) return false;
            using var stream=File.OpenRead(path);
            return Convert.ToHexString(SHA256.HashData(stream)).Equals(Expected,StringComparison.OrdinalIgnoreCase);
        }
        if (!Valid(exe))
        {
            try { using (var src=Resource("F_ckCensor.exe")) using (var dst=File.Create(temp)) src.CopyTo(dst);
                if (!Valid(temp)) throw new IOException("Контрольная сумма помощника не совпала.");
                File.Move(temp,exe,true);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
        using (var src=Resource("FkcLicense.txt")) using (var dst=File.Create(Path.Combine(dir,"LICENSE-F_ckCensor.txt"))) src.CopyTo(dst);
        Process.Start(new ProcessStartInfo(exe) { UseShellExecute=false, WorkingDirectory=dir });
    }
}

internal sealed class Panel : Form
{
    readonly RadioButton yandex = new() {Text="Яндекс Музыка",Appearance=Appearance.Button,AutoSize=true,Checked=true};
    readonly RadioButton spotify = new() {Text="Spotify",Appearance=Appearance.Button,AutoSize=true};
    readonly Button connect = new() {Text="Оригиналы ЯМ",AutoSize=true};
    readonly Button import = new() {Text="Открыть LRC",AutoSize=true};
    readonly Button genius = new() {Text="Genius ↗",AutoSize=true};
    readonly Button credits = new() {Text="Unison ↗",AutoSize=true,Visible=false};
    readonly Button toggle = new() {Text="Пауза / пуск",AutoSize=true};
    readonly Canvas canvas = new() {Dock=DockStyle.Fill};
    readonly Label state = new() {Text="Открой плеер и включи трек",AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft,Dock=DockStyle.Fill};
    readonly System.Windows.Forms.Timer clock = new() { Interval=55 };
    readonly System.Windows.Forms.Timer scan = new() { Interval=1100 };
    GlobalSystemMediaTransportControlsSessionManager? manager;
    GlobalSystemMediaTransportControlsSession? session;
    CancellationTokenSource? search;
    string key="";
    int generation=0, failed=0;
    bool busy=false, action=false, manual=false;
    Sample? sample;
    bool IsYandex => yandex.Checked;
    string SourceName => IsYandex ? "Яндекс Музыка" : "Spotify";

    internal Panel(bool fixture=false)
    {
        Text="Караоке";
        ClientSize=new Size(540,690);
        MinimumSize=new Size(520,510);
        StartPosition=FormStartPosition.CenterScreen;
        AutoScaleMode=AutoScaleMode.Dpi;
        Font=new Font("Segoe UI",10.5f);
        BackColor=Canvas.Base;
        ForeColor=Color.WhiteSmoke;
        try { Icon=System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
        var players=new FlowLayoutPanel {Height=40,Dock=DockStyle.Top,Padding=new Padding(8,4,0,0),WrapContents=false,AccessibleName="Плеер"};
        var top=new FlowLayoutPanel {Dock=DockStyle.Top, Height=37, Padding=new Padding(8,1,5,0), WrapContents=false};
        foreach (var b in new[] {yandex,spotify})
        {
            b.FlatStyle=FlatStyle.Flat;b.FlatAppearance.BorderColor=Color.FromArgb(61,62,73);
            b.FlatAppearance.CheckedBackColor=Color.FromArgb(68,76,108);b.BackColor=Color.FromArgb(31,32,41);
            b.ForeColor=Color.WhiteSmoke;b.Margin=new Padding(3,3,7,3);b.Padding=new Padding(5,0,5,0);
        }
        players.Controls.AddRange([yandex,spotify]);
        var bottom=new TableLayoutPanel {Dock=DockStyle.Bottom,Height=47,ColumnCount=2,Padding=new Padding(10,4,10,5)};
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
        bottom.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        bottom.Controls.Add(state);bottom.Controls.Add(toggle);
        foreach (var b in new[] {connect,import,genius,credits,toggle})
        {
            b.FlatStyle=FlatStyle.Flat;b.FlatAppearance.BorderColor=Color.FromArgb(61,62,73);
            b.BackColor=Color.FromArgb(31,32,41);b.ForeColor=Color.WhiteSmoke;
        }
        top.Controls.AddRange([connect,import,genius,credits]);
        Controls.Add(canvas);Controls.Add(bottom);Controls.Add(top);Controls.Add(players);
        async Task Changed(bool selected)
        {
            if (!selected) return;
            connect.Visible=IsYandex;
            if (fixture) return;
            Reset();await Probe();
        }
        yandex.CheckedChanged+=async (_,_)=>await Changed(yandex.Checked);
        spotify.CheckedChanged+=async (_,_)=>await Changed(spotify.Checked);
        connect.Click+=(_,_) =>
        {
            if (MessageBox.Show(this,"Откроется встроенный F_ckCensor. Интеграцию в Яндекс Музыку нужно включить там вручную. Она может потребовать перезапуска плеера.","Оригинальные версии",MessageBoxButtons.OKCancel,MessageBoxIcon.Information)!=DialogResult.OK) return;
            try { Helper.Open(); } catch { state.Text="Не удалось открыть встроенный F_ckCensor"; }
        };
        import.Click+=(_,_) =>
        {
            using var dialog=new OpenFileDialog{Filter="Синхронный текст (*.lrc)|*.lrc", CheckFileExists=true,Multiselect=false};
            if (dialog.ShowDialog(this)!=DialogResult.OK) return;
            try
            {
                if (new FileInfo(dialog.FileName).Length>800000) throw new IOException();
                var l=Lyrics.FromLrc(File.ReadAllText(dialog.FileName));
                if (l.Rows.Count==0) throw new IOException();
                search?.Cancel();manual=true;canvas.Data=l;credits.Visible=false;canvas.Invalidate();
                state.Text="Открыт локальный текст";
            }
            catch { state.Text="Не удалось прочитать LRC с таймингами"; }
        };
        genius.Click+=(_,_) =>
        {
            if (sample is null)return;
            OpenUrl("https://genius.com/search?q="+Uri.EscapeDataString(sample.Title+" "+sample.Artist));
        };
        credits.Click+=(_,_)=> { if (canvas.Data.Credit is { } address) OpenUrl(address); };
        toggle.Click+=async (_,_)=>await ControlAsync(null);
        canvas.Jump+=async (_,position)=>await ControlAsync(position);
        clock.Tick+=(_,_)=>{ if (canvas.Track?.Playing==true && (canvas.Data.Rows.Count>0 || !string.IsNullOrEmpty(canvas.Track.Title))) canvas.Invalidate(); };
        scan.Tick+=async (_,_)=>await Probe();
        FormClosed+=(_,_)=>{clock.Stop();scan.Stop();search?.Cancel();search?.Dispose();clock.Dispose();scan.Dispose();};
        if (fixture)
        {
            canvas.Track=new Sample("Огни на воде","Северная линия","Тест",3.12,180,false,DateTime.UtcNow);
            canvas.Data=Lyrics.FromLrc("[00:02.30]<00:02.30>Огни <00:02.90>на <00:03.45>воде\n[00:04.20]Слова идут за песней\n[00:06.43]И над нами тишина");
        }
        else
        {
            Shown+=async (_,_)=>{await Probe();clock.Start();scan.Start();};
        }
    }

    internal bool VerifyPlayerButtons()
    {
        if (!yandex.Visible || !spotify.Visible || !IsYandex) return false;
        spotify.Checked=true;
        var switched=spotify.Checked && !IsYandex && !connect.Visible;
        yandex.Checked=true;
        return switched && IsYandex && !spotify.Checked && connect.Visible;
    }

    static void OpenUrl(string address)
    { try { Process.Start(new ProcessStartInfo(address){UseShellExecute=true}); } catch { } }

    void Reset()
    {
        generation++;search?.Cancel();session=null;sample=null;key="";manual=false;failed=0;
        canvas.Track=null;canvas.Data=Lyrics.Empty;credits.Visible=false;canvas.Invalidate();
        toggle.Enabled=false;
    }

    async Task Probe()
    {
        if (busy || action || IsDisposed) return;
        busy=true;
        var n=generation;
        try
        {
            manager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            if (n!=generation || IsDisposed) return;
            var found=manager.GetSessions().Where(s=>Playback.Match(s.SourceAppUserModelId,IsYandex))
                .OrderByDescending(s=>s.GetPlaybackInfo().PlaybackStatus==GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
                .FirstOrDefault();
            var fresh=found is null?null:await Playback.Read(found);
            if (n!=generation || IsDisposed)return;
            if (fresh is null)
            {
                if (++failed>=2 && sample is not null) Reset();
                state.Text="Жду трек из "+SourceName;toggle.Enabled=false;return;
            }
            failed=0;session=found;sample=fresh;canvas.Track=fresh;
            if (manual && string.IsNullOrEmpty(key)) key=fresh.Key;
            if (manual && key!=fresh.Key) manual=false;
            var controls=found!.GetPlaybackInfo().Controls;
            toggle.Enabled=fresh.Playing?controls.IsPauseEnabled:controls.IsPlayEnabled;
            toggle.Text=fresh.Playing?"Пауза":"Продолжить";
            if (key!=fresh.Key && !manual)
            {
                key=fresh.Key;canvas.Data=Lyrics.Empty;credits.Visible=false;canvas.Invalidate();
                search?.Cancel();search?.Dispose();search=new CancellationTokenSource();
                _=FindAsync(fresh,search.Token,n);
            }
            else if (!manual && canvas.Data.Rows.Count>0) state.Text=fresh.Playing?"Синхронизация":"На паузе";
            canvas.Invalidate();
        }
        catch (Exception)
        {
            if (!IsDisposed && n==generation) {state.Text="Медиасессия недоступна на этом устройстве";toggle.Enabled=false;}
        }
        finally {busy=false;}
    }

    async Task FindAsync(Sample track,CancellationToken ct,int n)
    {
        if (track.Length<=0) {state.Text="Плеер не передал длину: открой текст LRC вручную";return;}
        state.Text="Ищу подходящие тайминги…";
        try
        {
            var lyrics=await Lookup.Find(track,ct);
            if (ct.IsCancellationRequested || n!=generation || track.Key!=key || IsDisposed) return;
            canvas.Data=lyrics;credits.Visible=lyrics.Credit is not null;canvas.Invalidate();
            state.Text=lyrics.Rows.Count>0?"Синхронизация":(lyrics.Plain.Length>0?"Текст найден без таймингов":"Тайминги не найдены");
        }
        catch (Exception) { if (!ct.IsCancellationRequested && !IsDisposed && n==generation)state.Text="Не удалось загрузить тайминги"; }
    }

    async Task ControlAsync(double? position)
    {
        if (session is not { } target || sample is not { } expected || action || busy || IsDisposed) return;
        var n=generation;action=true;var refresh=false;
        try
        {
            var live=await Playback.Read(target);
            if (n!=generation || IsDisposed || live?.Key!=expected.Key) return;
            var controls=target.GetPlaybackInfo().Controls;bool ok;
            if (position is { } seconds)
                ok=controls.IsPlaybackPositionEnabled && live.Length>0 && seconds>=0 && seconds<=live.Length &&
                  await target.TryChangePlaybackPositionAsync(TimeSpan.FromSeconds(seconds).Ticks);
            else if (live.Playing)
                ok=controls.IsPauseEnabled && await target.TryPauseAsync();
            else
                ok=controls.IsPlayEnabled && await target.TryPlayAsync();
            if (!IsDisposed && n==generation)
            {
                state.Text=ok?"Команда принята плеером":"Плеер не поддержал эту команду";
                refresh=ok;
            }
        }
        catch {if (!IsDisposed && n==generation) state.Text="Плеер не ответил";}
        finally {action=false;}
        if (refresh) await Probe();
    }
}

internal sealed class Canvas : Control
{
    internal static readonly Color Base=Color.FromArgb(17,17,23);
    internal Lyrics Data=Lyrics.Empty;
    internal Sample? Track;
    internal event EventHandler<double>? Jump;
    readonly List<(Rectangle rect,double time)> hits=[];
    readonly Font titleFont=new("Segoe UI",21,FontStyle.Bold);
    readonly Font rowFont=new("Segoe UI",19,FontStyle.Bold);
    readonly Font miniFont=new("Segoe UI",10);
    static readonly Color Accent=Color.FromArgb(180,190,255);
    internal Canvas(){DoubleBuffered=true;BackColor=Base;ResizeRedraw=true;AccessibleName="Текст песни";}

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        var g=e.Graphics;g.Clear(Base);g.SmoothingMode=SmoothingMode.AntiAlias;hits.Clear();
        var w=ClientSize.Width;var h=ClientSize.Height;
        if(w<80 || h<80)return;
        if (Track is not { } track)
        {
            TextRenderer.DrawText(g,"Включи трек",titleFont,new Rectangle(24,22,w-48,40),Color.WhiteSmoke,TextFormatFlags.EndEllipsis);
            return;
        }
        var at=track.AtNow;
        TextRenderer.DrawText(g,track.Title,titleFont,new Rectangle(23,13,w-46,45),Color.WhiteSmoke,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
        TextRenderer.DrawText(g,track.Artist,miniFont,new Rectangle(25,60,w-50,24),Color.Silver,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
        if (Data.Rows.Count==0)
            TextRenderer.DrawText(g,Data.Plain.Length>0?Data.Plain:"Жду текст…",rowFont,new Rectangle(25,125,w-50,h-180),Color.Silver,TextFormatFlags.WordBreak|TextFormatFlags.NoPrefix);
        else
        {
            var active=Data.At(at);
            const int height=62;
            var middle=(h+76)/2 - 20;
            if (active<0)
            {
                var left=Data.Rows[0].Start-at;
                var counter=left>3?"•••":Math.Max(1,Math.Ceiling(left)).ToString(CultureInfo.InvariantCulture);
                TextRenderer.DrawText(g,counter,titleFont,new Rectangle(25,middle-55,w-50,44),Accent);
            }
            var begin=Math.Max(0,active-3);
            var end=Math.Min(Data.Rows.Count,Math.Max(1,active)+4);
            var saved=g.Save();g.SetClip(new Rectangle(0,94,w,Math.Max(0,h-136)));
            for (var i=begin;i<end;i++)
            {
                var row=Data.Rows[i];
                var y=middle+(i-Math.Max(0,active))*height;
                if (y<45 || y>=h-46)continue;
                var bounds=new Rectangle(25,y,w-52,height-5);
                hits.Add((Rectangle.Intersect(bounds,new Rectangle(0,94,w,h-136)),row.Start));
                if (i==active && row.Words.Count>0)
                {
                    var x=bounds.X;var lineY=y;
                    foreach (var word in row.Words)
                    {
                        var stringSize=TextRenderer.MeasureText(g,word.Text+" ",rowFont,Size.Empty,TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix);
                        if (x + stringSize.Width > w-24) {x=bounds.X;lineY+=30;}
                        if (lineY>=bounds.Bottom-12)break;
                        var r=new Rectangle(x,lineY,stringSize.Width+1,36);
                        TextRenderer.DrawText(g,word.Text,rowFont,r,Accent,TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix|TextFormatFlags.SingleLine);
                        var f=Math.Clamp((at-word.Start)/Math.Max(.04,word.End-word.Start),0,1);
                        if (f>0)
                        {
                            var s=g.Save();g.SetClip(new Rectangle(r.X,r.Y,(int)Math.Ceiling(r.Width*f),r.Height),CombineMode.Intersect);
                            TextRenderer.DrawText(g,word.Text,rowFont,r,Color.White,TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix|TextFormatFlags.SingleLine|TextFormatFlags.PreserveGraphicsClipping);
                            g.Restore(s);
                        }
                        x+=stringSize.Width;
                    }
                }
                else TextRenderer.DrawText(g,row.Text,rowFont,bounds,i==active?Color.White:Color.FromArgb(126,127,141),
                    TextFormatFlags.WordBreak|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
            }
            g.Restore(saved);
        }
        if(track.Length>0)
        {
            using var baseBrush=new SolidBrush(Color.FromArgb(57,59,71));using var filled=new SolidBrush(Accent);
            g.FillRectangle(baseBrush,25,h-37,w-50,3);
            g.FillRectangle(filled,25,h-37,(float)((w-50)*Math.Clamp(at/track.Length,0,1)),3);
        }
        var stamp=TimeSpan.FromSeconds(at);
        TextRenderer.DrawText(g,$"{(int)stamp.TotalMinutes}:{stamp.Seconds:00}",miniFont,new Rectangle(24,h-30,130,21),Color.Silver);
    }
    protected override void OnMouseDown(MouseEventArgs e)
    {
        base.OnMouseDown(e);if(e.Button!=MouseButtons.Left)return;
        if (Track is {Length:>0} trk && e.Y>=Height-47 && e.Y<Height-25)
        {Jump?.Invoke(this,trk.Length*Math.Clamp((e.X-25.0)/Math.Max(1,Width-50),0,1));return;}
        foreach(var hit in hits) if(hit.rect.Contains(e.Location)){Jump?.Invoke(this,hit.time);return;}
    }
    protected override void Dispose(bool disposing)
    { if (disposing) {titleFont.Dispose();rowFont.Dispose();miniFont.Dispose();} base.Dispose(disposing); }
}
