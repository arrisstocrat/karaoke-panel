import SwiftUI
import ImageIO
import AppKit
import UniformTypeIdentifiers
import Darwin
import ApplicationServices

struct Piece: Equatable,Sendable { let at: Double; let text: String; var until:Double?=nil; var joined=false }
struct Lyric: Identifiable,Sendable {
    let id: Int; let at: Double; let text: String; let pieces: [Piece]
    var backing:[Piece]=[]
}
enum LRC {
    static let line = try! NSRegularExpression(pattern: #"\[(\d{1,4}):([0-5]\d)(?:[.:](\d{1,3}))?\]"#)
    static let word = try! NSRegularExpression(pattern: #"<(\d{1,4}):([0-5]\d)(?:[.:](\d{1,3}))?>"#)
    static let offset = try! NSRegularExpression(pattern: #"\[offset:\s*([+-]?\d+)\]"#, options: .caseInsensitive)
    static func stamp(_ s: NSString, _ m: NSTextCheckingResult) -> Double {
        let f = m.range(at: 3)
        return Double(s.substring(with: m.range(at: 1)))! * 60 + Double(s.substring(with: m.range(at: 2)))! + (f.location != NSNotFound ? (Double(s.substring(with: f)) ?? 0) / pow(10, Double(f.length)) : 0)
    }
    static func parse(_ raw: String) -> [Lyric] {
        let whole = raw as NSString
        let delta = offset.firstMatch(in: raw, range: NSRange(location: 0, length: whole.length)).flatMap{Double(whole.substring(with: $0.range(at: 1)))}.map{min(300,max(-300,$0/1000))} ?? 0
        var rows: [(Double,String,[Piece])] = []
        for string in raw.components(separatedBy: .newlines) {
            let s = string as NSString
            let tags = line.matches(in: string, range: NSRange(location: 0, length: s.length))
            guard let last = tags.last else { continue }
            let tail = s.substring(from: NSMaxRange(last.range))
            let t = tail as NSString
            let wr = NSRange(location: 0, length: t.length)
            let marks = word.matches(in: tail, range: wr)
            let plain = word.stringByReplacingMatches(in: tail, range: wr, withTemplate: "").trimmingCharacters(in: .whitespaces)
            var wordPieces: [Piece] = []
            if let first = marks.first {
                if first.range.location > 0 { wordPieces.append(Piece(at: stamp(s, tags[0]), text: t.substring(to: first.range.location))) }
                for (i,m) in marks.enumerated() {
                    let from=NSMaxRange(m.range), to=i+1<marks.count ? marks[i+1].range.location : t.length
                    if to>from { wordPieces.append(Piece(at:stamp(t,m),text:t.substring(with:NSRange(location:from,length:to-from)))) }
                }
            }
            for m in tags {
                let at = stamp(s,m)
                let shift = at - stamp(s,tags[0]) + delta
                rows.append((max(0,at+delta), plain, wordPieces.map {Piece(at:max(0,$0.at+shift),text:$0.text)}))
            }
        }
        let sorted = rows.enumerated().sorted { $0.element.0 == $1.element.0 ? $0.offset < $1.offset : $0.element.0 < $1.element.0 }
        return sorted.enumerated().map { n,x in Lyric(id:n,at:x.element.0,text:x.element.1,pieces:x.element.2) }
    }
    static func active(_ lines:[Lyric], _ t:Double) -> Int? {
        var lo=0, hi=lines.count
        while lo<hi { let mid=(lo+hi)/2; if lines[mid].at<=t {lo=mid+1} else {hi=mid} }
        return lo==0 ? nil : lo-1
    }
}

enum WordTiming {
    static func guess(_ text:String, after start:Double, before end:Double) -> [Piece] {
        let s=text as NSString
        let regex=try! NSRegularExpression(pattern:#"\S+\s*"#)
        let words=regex.matches(in:text,range:NSRange(location:0,length:s.length)).map{s.substring(with:$0.range)}
        guard words.count>1 else{return words.map{Piece(at:start,text:$0)}}
        let vowels=Set("аеёиоуыэюяaeiouy")
        let weights=words.map{w in
            Double(max(1,w.lowercased().filter{vowels.contains($0)}.count)) + (w.trimmingCharacters(in:.whitespaces).last.map{",;:.!?".contains($0)} == true ? 0.3 : 0)
        }
        let span=min(max(0.10,end-start), max(1.0,Double(words.count)*0.58))
        let all=weights.reduce(0,+)
        var elapsed=0.0
        return zip(words,weights).map{word,weight in
            defer {elapsed+=weight}
            return Piece(at:start+span*elapsed/all,text:word)
        }
    }
    static func active(_ pieces:[Piece], at time:Double)->Int? {pieces.lastIndex{$0.at <= time}}
}
struct PausePosition {
    private var rejected:Double?
    private var paused=false
    mutating func reset() {rejected=nil;paused=false}
    mutating func target(_ target:Double, previous:Double, playing:Bool, confirmedSeek:Bool)->Double {
        if playing {reset();return target}
        defer {paused=true}
        if confirmedSeek {rejected=nil;return target}
        // The bridge may stop extrapolating at pause without receiving a new
        // media position. That replays the old anchor, not a real seek.
        if !paused && previous-target > 0.75 {rejected=target;return previous}
        if let rejected {
            if abs(rejected-target)<0.075 {return previous}
            self.rejected=nil
        }
        return target
    }
}
enum SeekBar {
    static func seconds(_ x:Double,width:Double,duration:Double)->Double? {
        guard x.isFinite,width.isFinite,width>0,duration.isFinite,duration>0 else{return nil}
        return min(1,max(0,x/width))*duration
    }
}
enum LineSeek {
    static func position(_ line:Double,shift:Double,track:YandexState,now:Double)->Double? {
        let age=now-Double(track.atUnixMs)/1000
        guard line.isFinite,shift.isFinite,!track.title.isEmpty,
              age >= -0.5,age<5,track.durationMs>0,
              line >= 0,line < Double(track.durationMs)/1000 else{return nil}
        return min(max(0,(Double(track.durationMs)/1000)-0.1),max(0,line-shift+0.035))
    }
}
// View-only cue. A seek never modifies the times in the song or the target
// sent to the player. Sample the existing monotonic paint clock until the
// player acknowledges the request, with no display link or extra timer.
struct SeekCue {
    let line:Double
    let issued:Double
    func sample(actual:Double,pending:Double?,shift:Double,playing:Bool,paint:Double,next:Double)->Double {
        guard let pending else{return actual+shift}
        let start=max(line,pending+shift)
        let elapsed=playing ? min(0.85,max(0,paint-issued)) : 0
        return min(max(line,next-0.001),start+elapsed)
    }
}
struct ReadClock {
    static func presented(previous:Double, target:Double, elapsed:Double, playing:Bool, freshSample:Bool)->Double {
        if !playing || elapsed<=0 || elapsed>0.45 {return target}
        let lead=previous+elapsed
        let gap=target-lead
        if abs(gap)>0.42 {return target}
        // Follow a monotonic clock between samples; reconcile only gradually for small clock jitter.
        return lead + max(-0.025,min(0.025,gap * (freshSample ? 0.25 : 0.035)))
    }
}



enum MusicTransport {
    struct Beacon:Decodable {let version:Int;let at:Double}
    struct Command:Encodable {let id:String;let at:Int64;let op:String;let title:String;let artist:String;let seconds:Double?}
    static let directory=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("local.ivan.karaokepanel")
    static func send(_ op:String, for track:YandexState, to seconds:Double?=nil, base:URL=MusicTransport.directory) throws -> Bool {
        let directory=base
        let marker=directory.appendingPathComponent("transport-v1.json")
        var st=stat()
        guard lstat(marker.path,&st)==0,(st.st_mode&S_IFMT)==S_IFREG,st.st_uid==getuid(),st.st_mode&0o077==0,st.st_size<1024,
              let data=try? Data(contentsOf:marker),let beacon=try? JSONDecoder().decode(Beacon.self,from:data),
              beacon.version==1,abs(Date().timeIntervalSince1970-beacon.at/1000)<4 else{return false}
        let message=Command(id:UUID().uuidString,at:Int64(Date().timeIntervalSince1970*1000),op:op,title:track.title,artist:track.artist,seconds:seconds)
        let bytes=try JSONEncoder().encode(message)
        var path=(directory.path+"/.control-XXXXXX").utf8CString
        let fd=path.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let first=buf.baseAddress else{return -1};return mkstemp(first)
        }
        guard fd>=0 else{throw CocoaError(.fileWriteUnknown)}
        let temporary=String(decoding:path.dropLast().map{UInt8(bitPattern:$0)},as:UTF8.self)
        defer { _=unlink(temporary) }
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        try file.write(contentsOf:bytes)
        try file.close()
        guard rename(temporary,directory.appendingPathComponent("control-v1.json").path)==0 else{throw CocoaError(.fileWriteUnknown)}
        return true
    }
}

enum YandexControls {
    enum Failure: String, Error {
        case permission="Плеер не принял системное управление. Повторно разрешение не запрашиваю."
        case app="Открой окно Яндекс Музыки."
        case slider="Яндекс Музыка не показала доступный ползунок текущего трека."
        case button="Кнопка этого трека не найдена. Открой обычное окно Яндекс Музыки."
        case rejected="Яндекс Музыка не приняла команду."
    }
    static let scrubLabels:Set<String>=["управление таймкодом","manage time code","таймкодты басқару","taymkod bilan boshqarish"]
    static func canonical(_ s:String)->String {s.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()}
    static func scrubMatches(_ labels:Set<String>, maximum:Double, duration:Double)->Bool {
        !labels.isDisjoint(with:scrubLabels) && duration > 0 && maximum > 0 && abs(maximum-duration) <= 2
    }
    static func read(_ el:AXUIElement,_ attr:String)->CFTypeRef? {
        var out:CFTypeRef?
        return AXUIElementCopyAttributeValue(el,attr as CFString,&out) == .success ? out : nil
    }
    static func children(_ e:AXUIElement,_ key:String="AXChildren")->[AXUIElement] {
        read(e,key) as? [AXUIElement] ?? []
    }
    static func labels(_ e:AXUIElement)->Set<String> {
        Set(["AXTitle","AXDescription","AXLabel","AXHelp"].compactMap{(read(e,$0) as? String).map{canonical($0)}})
    }
    static func role(_ e:AXUIElement)->String {read(e,"AXRole") as? String ?? ""}
    static func tree(roots:[AXUIElement],cap:Int,depth:Int,where test:(AXUIElement)->Bool)->[AXUIElement] {
        var queue=roots.map{($0,0)}, i=0, found:[AXUIElement]=[]
        let stopAt=ProcessInfo.processInfo.systemUptime+0.35
        while i<queue.count && i<cap && found.count<4 && ProcessInfo.processInfo.systemUptime<stopAt {
            let (el,d)=queue[i];i+=1
            if test(el), !found.contains(where:{CFEqual($0,el)}) {found.append(el)}
            if d<depth && queue.count<cap {queue.append(contentsOf:children(el).prefix(cap-queue.count).map{($0,d+1)})}
        }
        return found
    }
    static func root() throws -> AXUIElement {
        guard AXIsProcessTrusted() else {throw Failure.permission}
        let apps=NSRunningApplication.runningApplications(withBundleIdentifier:"ru.yandex.desktop.music").filter{!$0.isTerminated}
        guard apps.count==1,let app=apps.first else{throw Failure.app}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.10)
        return root
    }
    static func scrubs(_ root:AXUIElement,duration:Double)->[AXUIElement] {
        let windows=children(root,"AXWindows")
        if windows.isEmpty {return []}
        return tree(roots:windows,cap:1700,depth:21){e in
            guard role(e)=="AXSlider",let max=(read(e,"AXMaxValue") as? NSNumber)?.doubleValue else{return false}
            return scrubMatches(labels(e),maximum:max,duration:duration)
        }
    }
    static func seek(_ seconds:Double,duration:Double) throws {
        let root=try root()
        let options=scrubs(root,duration:duration).filter{e in
            var set=DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(e,"AXValue" as CFString,&set) == .success && set.boolValue
        }
        guard options.count==1,let el=options.first else{throw Failure.slider}
        let desired=max(0,min(duration-0.1,seconds))
        guard AXUIElementSetAttributeValue(el,"AXValue" as CFString,NSNumber(value:desired)) == .success else{throw Failure.rejected}
    }
    static func wantedLabels(playing:Bool)->Set<String> {
        playing ? ["пауза","pause","пауза моей волны","pause my wave","pauza","үзіліс"] :
        ["воспроизведение","воспроизвести","play","playback","включить мою волну","play my wave","ijro","ойнату"]
    }
    static func toggle(playing:Bool,duration:Double) throws {
        let root=try root(), wanted=wantedLabels(playing:playing)
        if let menus=read(root,"AXMenuBar"),CFGetTypeID(menus)==AXUIElementGetTypeID() {
            let m=menus as! AXUIElement
            let buttons=tree(roots:[m],cap:180,depth:7){role($0)=="AXMenuItem" && !labels($0).isDisjoint(with:wanted)}
            if buttons.count==1, let button=buttons.first {
                guard AXUIElementPerformAction(button,"AXPress" as CFString) == .success else{throw Failure.rejected}
                return
            }
        }
        for slider in scrubs(root,duration:duration) {
            var current=slider
            for _ in 0..<4 {
                guard let p=read(current,"AXParent"),CFGetTypeID(p)==AXUIElementGetTypeID() else{break}
                current=p as! AXUIElement
                let buttons=tree(roots:[current],cap:170,depth:8){role($0)=="AXButton" && !labels($0).isDisjoint(with:wanted)}
                if buttons.count==1,let button=buttons.first {
                    guard AXUIElementPerformAction(button,"AXPress" as CFString) == .success else{throw Failure.rejected}
                    return
                }
                if buttons.count>1 {break}
            }
        }
        throw Failure.button
    }
}
enum Intro {
    static func mode(now:Double, first:Double) -> Int? {
        let left=first-now
        guard left>0 else{return nil}
        return left>3 ? 0 : Int(ceil(left))
    }
}

struct Hit: Decodable, Identifiable {
    let id:Int; let trackName:String; let artistName:String; let albumName:String?
    let duration:Double?; let syncedLyrics:String?; let instrumental:Bool?; let plainLyrics:String?
    var enhancedLRC:String? = nil
    enum CodingKeys:String,CodingKey {case id,trackName,artistName,albumName,duration,syncedLyrics,instrumental,lyricsfile,plainLyrics}
    init(from decoder:Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        id=try c.decode(Int.self,forKey:.id)
        trackName=try c.decode(String.self,forKey:.trackName)
        artistName=try c.decode(String.self,forKey:.artistName)
        albumName=try? c.decodeIfPresent(String.self,forKey:.albumName)
        duration=try? c.decodeIfPresent(Double.self,forKey:.duration)
        syncedLyrics=try? c.decodeIfPresent(String.self,forKey:.syncedLyrics)
        instrumental=try? c.decodeIfPresent(Bool.self,forKey:.instrumental)
        plainLyrics=try? c.decodeIfPresent(String.self,forKey:.plainLyrics)
        enhancedLRC=try? c.decodeIfPresent(String.self,forKey:.lyricsfile)
    }
    var timed:String {
        if let enhancedLRC, enhancedLRC.contains("<"), LRC.parse(enhancedLRC).contains(where:{ !$0.pieces.isEmpty }) {return enhancedLRC}
        return syncedLyrics ?? ""
    }
}

enum PlainGenius {
    struct Result:Decodable {
        let title:String
        let url:String
        let artist:Artist?
        let primary:[Artist]?
        let featured:[Artist]?
        let display:String?
        struct Artist:Decodable {let name:String}
        enum CodingKeys:String,CodingKey {
            case title,url,artist="primary_artist",primary="primary_artists"
            case featured="featured_artists",display="artist_names"
        }
        func matches(_ requested:String)->Bool {
            func names(_ value:String)->[String] {
                value.replacingOccurrences(of:#"(?i)\s+(?:&|feat\.?|ft\.?|featuring)\s+"#,with:",",options:.regularExpression)
                    .components(separatedBy:",").map(Match.norm).sorted()
            }
            let wanted=names(requested)
            guard !wanted.contains("") else{return false}
            if let primary,!primary.isEmpty {
                let credited=(primary+(featured ?? [])).map{$0.name}
                return names(credited.joined(separator:","))==wanted
            }
            if let display,!display.isEmpty {return names(display)==wanted}
            guard let artist else{return false}
            return names(([artist]+(featured ?? [])).map{$0.name}.joined(separator:","))==wanted
        }
    }
    struct Search:Decodable {
        let response:Response
        struct Response:Decodable {let sections:[Section]}
        struct Section:Decodable {
            let hits:[Hit]
            enum Keys:String,CodingKey {case type,hits}
            init(from decoder:Decoder)throws {
                let values=try decoder.container(keyedBy:Keys.self)
                let type=try values.decode(String.self,forKey:.type)
                // Non-song results (artists in particular) have a different schema.
                hits=type=="song" ? try values.decode([Hit].self,forKey:.hits) : []
            }
        }
        struct Hit:Decodable {
            let result:Result?
            enum Keys:String,CodingKey {case result}
            init(from decoder:Decoder)throws {
                let c=try decoder.container(keyedBy:Keys.self)
                result=try? c.decode(Result.self,forKey:.result)
            }
        }
    }
    static func select(_ data:Data,title:String,artist:String)throws -> URL? {
        let parsed=try JSONDecoder().decode(Search.self,from:data)
        let matches=parsed.response.sections.flatMap(\.hits).compactMap(\.result).filter {
            sameTitle(title,$0.title) && $0.matches(artist)
        }
        let exact=matches.filter{Match.norm($0.title)==Match.norm(title)}
        let urls=Set((exact.isEmpty ? matches : exact).compactMap{URL(string:$0.url)}.filter(allowed))
        return urls.count==1 ? urls.first : nil
    }
    static func allowed(_ u:URL)->Bool {
        u.scheme=="https" && (u.host=="genius.com" || u.host=="www.genius.com") && u.user==nil && u.port==nil && u.path.hasSuffix("-lyrics")
    }
    // Genius commonly appends an English translation or transliteration.
    // Accept that suffix only on the provider title, not a local version tag.
    static func sameTitle(_ current:String,_ provider:String)->Bool {
        if Match.norm(current)==Match.norm(provider) {return true}
        guard current.range(of:#"[А-Яа-яЁё]"#,options:.regularExpression) != nil,
              let suffix=provider.range(of:#"\s+\([A-Za-z][A-Za-z0-9 .’'&!,?:-]{1,80}\)\s*$"#,options:.regularExpression),
              let edition=provider[suffix].split(separator:"(").last else{return false}
        let tags=Set(Match.norm(String(edition)).split(separator:" "))
        let excluded:Set<Substring>=["live","remix","remake","cover","acoustic","karaoke","demo","instrumental","acapella","sped","slowed","reverb","remaster","remastered","radio","edit","extended","version","clean","explicit","translation","english","romanized","nightcore","unplugged"]
        return tags.isDisjoint(with:excluded) && Match.norm(String(provider[..<suffix.lowerBound]))==Match.norm(current)
    }
    static func lookup(_ title:String,_ artist:String)->URL? {
        var c=URLComponents(string:"https://genius.com/api/search/multi")
        c?.queryItems=[URLQueryItem(name:"per_page",value:"5"),URLQueryItem(name:"q",value:title+" "+artist)]
        return c?.url
    }
    static func parseHTML(_ page:String)->String? {
        let source=page as NSString
        let rule=try! NSRegularExpression(pattern:#"<div\b[^>]*\bdata-lyrics-container\s*=\s*['"]true['"][^>]*>"#,options:.caseInsensitive)
        let tags=try! NSRegularExpression(pattern:#"</?div\b[^>]*>"#,options:.caseInsensitive)
        let full=NSRange(location:0,length:source.length)
        var chunks:[String]=[], next=0
        for match in rule.matches(in:page,range:full).prefix(25) {
            if match.range.location<next {continue}
            let start=NSMaxRange(match.range);var level=1
            for tag in tags.matches(in:page,range:NSRange(location:start,length:source.length-start)).prefix(1500) {
                let t=source.substring(with:tag.range).lowercased()
                if t.hasPrefix("</") {level-=1}else{level+=1}
                if level==0 {
                    chunks.append(source.substring(with:NSRange(location:start,length:tag.range.location-start)))
                    next=NSMaxRange(tag.range);break
                }
            }
        }
        let joined=chunks.joined(separator:"\n").replacingOccurrences(of:#"(?is)<(?:script|style)\b[^>]*>.*?</(?:script|style)>"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?i)<br\s*/?>|</(?:div|p)>"#,with:"\n",options:.regularExpression)
            .replacingOccurrences(of:"<[^>]+>",with:"",options:.regularExpression)
        var result=joined
        for (a,b) in [("&nbsp;"," "),("&quot;","\""),("&rsquo;","’"),("&lsquo;","‘"),("&apos;","'"),("&#39;","'"),("&lt;","<"),("&gt;",">"),("&amp;","&")] {
            result=result.replacingOccurrences(of:a,with:b)
        }
        let wrapped=result.components(separatedBy:.newlines).map{$0.trimmingCharacters(in:.whitespaces)}
            .filter{ !$0.isEmpty && !["embed","you might also like"].contains($0.lowercased()) && $0.range(of:#"^\d+ Contributors?$"#,options:[.regularExpression,.caseInsensitive])==nil }
            .joined(separator:"\n")
        return wrapped.count>=20 && wrapped.count<35_000 ? wrapped : nil
    }
}



enum BrowserLyrics {
    static let marker="KARAOKE-GENIUS/1\n"
    struct Payload:Decodable {
        let title:String,artist:String,url:String,lyrics:String
        let sentAt:Double
    }
    static func primary(_ s:String)->String {
        let clean=s.replacingOccurrences(of:#"\s+[\(\[]?(?:feat\.?|ft\.?|featuring|при уч\.)\s+.+$"#,with:"",options:[.regularExpression,.caseInsensitive])
        return Match.norm(clean)
    }
    static func check(_ input:String, title:String, artist:String, now:Double)->Payload? {
        guard input.hasPrefix(marker),input.utf8.count<130_000,
            let result=try? JSONDecoder().decode(Payload.self,from:Data(input.dropFirst(marker.count).utf8)),
            let url=URL(string:result.url),PlainGenius.allowed(url),
            !title.isEmpty,!artist.isEmpty, PlainGenius.sameTitle(title,result.title),
            primary(artist)==primary(result.artist),
            result.lyrics.count>=20,result.lyrics.count<35_000,
            now-result.sentAt/1000 >= -5,now-result.sentAt/1000<600 else{return nil}
        return result
    }
}

enum VerifiedPage {
    static let sofia=URL(string:"https://www.pesni.net/text/pepel-nahudi-feat-slattcrank/sofia")!
    static let oneCall=URL(string:"https://www.pesni.net/text/pepel-nahudi-feat-slattcrank/one-call")!
    static let face=URL(string:"https://www.pesni.net/text/face/yumorist")!
    static func match(_ title:String,_ artist:String)->URL? {
        let t=Match.norm(title),a=Match.norm(artist)
        if a=="face",["юморист","yumorist"].contains(t) {return face}
        guard ["pepel nahudi","pepel nahudi slattcrank","pepel nahudi feat slattcrank"].contains(a) else{return nil}
        if t=="sofia" {return sofia}; if t=="one call" {return oneCall}; return nil
    }
    static func badLRCLib(_ title:String,_ artist:String)->Bool { match(title,artist)==oneCall }
    static func parse(_ page:String,title:String="SOFIA")->String? {
        let isFace=title=="Юморист"
        let artist=isFace ? "FACE" : "Pepel Nahudi (feat. Slattcrank)"
        guard ["SOFIA","ONE CALL","Юморист"].contains(title),page.contains("data-quote-title-value=\""+title+"\""),
                page.contains("data-quote-artist-value=\""+artist+"\""),
                let range=page.range(of:#"(?is)<div\s+class=['"]song-block-text['"]\s*>(.*?)</div>"#,options:.regularExpression) else{return nil}
        let block=String(page[range]).replacingOccurrences(of:#"(?is)<div\s+class=['"]song-block-text['"]\s*>"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?is)</div>\s*$"#,with:"",options:.regularExpression)
        return PlainGenius.parseHTML("<div data-lyrics-container=\"true\">"+block+"</div>")
    }
}

enum URLs {
    static func search(_ title:String,_ artist:String) -> URL {
        var c=URLComponents(string:"https://lrclib.net/api/search")!
        c.queryItems=[URLQueryItem(name:"track_name",value:title),URLQueryItem(name:"artist_name",value:artist)]
        return c.url!
    }
    static func genius(_ title:String,_ artist:String) -> URL {
        var c=URLComponents(string:"https://genius.com/search")!
        c.queryItems=[URLQueryItem(name:"q",value:"\(artist) \(title)")]
        return c.url!
    }
}
final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?)->Void) { completionHandler(nil) }
}

struct YandexState: Decodable,Sendable {
    let title:String, artist:String, trackId:String
    let album:String?
    let playing:Bool, positionKnown:Bool
    let durationMs:Int64, positionMs:Int64, atUnixMs:Int64
    var key:String {
        if !trackId.isEmpty {return trackId}
        return title+" · "+artist+" · "+String(durationMs)
    }
    func time(at clock:Double)->Double? {
        let age=clock-Double(atUnixMs)/1000
        guard age >= -0.5,age <= 5,positionKnown,positionMs>=0,durationMs>0 else{return nil}
        return max(0,min(Double(durationMs)/1000,Double(positionMs)/1000+(playing ? max(0,age) : 0)))
    }
}

enum SpotifyBridge {
    enum Failure:Error {case permission, unavailable}
    static let source = """
    on run argv
        with timeout of 3 seconds
            tell application id "com.spotify.client"
                set tr to current track
                set link to spotify url of tr
                if item 1 of argv is not "read" then
                    if link is not item 2 of argv then error "Track changed"
                    if item 1 of argv is "seek" then
                        set player position to ((item 3 of argv as integer) / 1000)
                    else if item 1 of argv is "play" then
                        play
                    else if item 1 of argv is "pause" then
                        pause
                    end if
                    return "ok"
                end if
                set playingNow to player state is playing
                set unitSep to ASCII character 31
                return link & unitSep & (name of tr) & unitSep & (artist of tr) & unitSep & (album of tr) & unitSep & (duration of tr as text) & unitSep & (((player position) * 1000) as integer as text) & unitSep & (playingNow as text)
            end tell
        end timeout
    end run
    """
    static func run(_ args:[String]) throws -> String {
        let p=Process(), output=Pipe(), error=Pipe()
        p.executableURL=URL(fileURLWithPath:"/usr/bin/osascript")
        p.arguments=["-e",source,"--"]+args
        p.standardOutput=output;p.standardError=error
        try p.run()
        p.waitUntilExit()
        let err=String(decoding:error.fileHandleForReading.readDataToEndOfFile(),as:UTF8.self)
        guard p.terminationStatus==0 else {throw err.contains("-1743") ? Failure.permission : Failure.unavailable}
        let data=output.fileHandleForReading.readDataToEndOfFile()
        guard data.count < 8192 else{throw Failure.unavailable}
        return String(decoding:data,as:UTF8.self).trimmingCharacters(in:.newlines)
    }
    static func snapshot(_ raw:String,now:Double)->YandexState? {
        let f=raw.components(separatedBy:"\u{1F}")
        guard f.count==7,valid(f[0]),!f[1].isEmpty,
              let duration=Int64(f[4]),duration>0,duration<=86_400_000,
              let pos=Int64(f[5]),pos>=0,["true","false"].contains(f[6]) else{return nil}
        // The native client has been seen returning milliseconds, despite the
        // scripting dictionary saying seconds. Reconcile with position.
        let ms=duration>=10_000 ? duration : duration*1000
        guard pos<=ms+1500 else{return nil}
        return YandexState(title:f[1],artist:f[2],trackId:f[0],album:f[3],playing:f[6]=="true",
            positionKnown:true,durationMs:ms,positionMs:min(pos,ms),atUnixMs:Int64(now*1000))
    }
    static func valid(_ uri:String)->Bool {
        uri.range(of:"^spotify:track:[A-Za-z0-9]{22}$",options:.regularExpression) != nil
    }
    static func command(_ op:String,track:YandexState,target:Double?)throws {
        guard valid(track.trackId),["play","pause","seek"].contains(op) else{throw Failure.unavailable}
        var args=[op,track.trackId]
        if op=="seek" {
            guard let target,target.isFinite,target>=0,target*1000<=Double(track.durationMs) else{throw Failure.unavailable}
            args.append(String(Int64(target*1000)))
        }
        guard try run(args)=="ok" else {throw Failure.unavailable}
    }
}

enum Match {
    static func metadataChanged(duration:Int64,album:String,now:YandexState)->Bool {
        guard now.durationMs>0 else{return false}
        return duration==0 || abs(Double(duration)-Double(now.durationMs))>1_200 || album != norm(now.album ?? "")
    }
    static func norm(_ s:String)->String {
        s.lowercased().replacingOccurrences(of:"ё",with:"е").components(separatedBy:CharacterSet.alphanumerics.inverted).filter{!$0.isEmpty}.joined(separator:" ")
    }
    static func confidence(_ h:Hit,_ p:YandexState)->Double? {
        guard norm(h.trackName)==norm(p.title), norm(h.artistName)==norm(p.artist),
            let d=h.duration,p.durationMs>0 else{return nil}
        let gap=abs(d-Double(p.durationMs)/1000)
        guard gap <= 1.20 else{return nil}
        let album=norm(p.album ?? "")
        guard album.isEmpty || norm(h.albumName ?? "")==album else{return nil}
        return gap+(!album.isEmpty ? -4 : 0)
    }
}

// Artwork is separate from the lyric and playback clocks. No positions,
// playback state, or local bridge identifiers leave the app.
struct CoverKey:Hashable,Sendable {
    let title:String,artist:String,album:String,trackID:String
    let duration:Int64
    init?(_ state:YandexState) {
        guard !state.title.isEmpty,!state.artist.isEmpty,state.durationMs>0 else{return nil}
        title=state.title;artist=state.artist;album=state.album ?? ""
        duration=state.durationMs;trackID=state.trackId
    }
    var query:URL? {
        var url=URLComponents(string:"https://api.music.yandex.net/search")
        url?.queryItems=[URLQueryItem(name:"text",value:artist+" "+title),
                         URLQueryItem(name:"type",value:"track"),URLQueryItem(name:"page",value:"0"),
                         URLQueryItem(name:"nocorrect",value:"true")]
        if let encoded=url?.percentEncodedQuery {url?.percentEncodedQuery=encoded.replacingOccurrences(of:"+",with:"%2B")}
        return url?.url
    }
    static func imageURL(_ raw:String)->URL? {
        var path=raw
        if path.hasPrefix("https://") {path.removeFirst(8)}
        if path.hasPrefix("//") {path.removeFirst(2)}
        guard path.hasPrefix("avatars.yandex.net/get-music-content/"),
              path.hasSuffix("/%%"),!path.contains(".."),path.count<512,
              path.dropLast(2).utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,47,95].contains($0) }) else{return nil}
        return URL(string:"https://"+path.dropLast(2)+"100x100")
    }
    func select(_ data:Data)->URL? {
        typealias Obj=[String:Any]
        guard let root=try? JSONSerialization.jsonObject(with:data) as? Obj,
              let result=root["result"] as? Obj,let tracks=result["tracks"] as? Obj,
              let rows=tracks["results"] as? [Obj] else{return nil}
        let song=Match.norm(title),performer=Match.norm(artist),release=Match.norm(album)
        guard !song.isEmpty,!performer.isEmpty else{return nil}
        var best:(url:URL,score:Int64)?
        for row in rows.prefix(40) {
            guard let name=row["title"] as? String,let artists=row["artists"] as? [Obj],
                  let length=row["durationMs"] as? Int64,length>0 else{continue}
            let version=row["version"] as? String ?? ""
            let full=Match.norm(name+" "+version)
            guard song==full || song==Match.norm(name) else{continue}
            let credits=artists.compactMap{$0["name"] as? String}
            let names=Match.norm(credits.joined(separator:" "))
            guard performer==names || performer==Match.norm(credits.first ?? "") else{continue}
            let albums=row["albums"] as? [Obj] ?? []
            let matched=albums.first{!release.isEmpty && Match.norm($0["title"] as? String ?? "")==release}
            let id=(row["id"] as? NSNumber)?.stringValue ?? (row["id"] as? String ?? "")
            let sameID = !id.isEmpty && id==trackID
            let gap=abs(length-duration)
            guard gap<=2500 || sameID else{continue}
            guard sameID || release.isEmpty || matched != nil else{continue}
            guard sameID || song==full || (matched != nil && gap<=1000) else{continue}
            let sources=[matched?["coverUri"],row["coverUri"],albums.first?["coverUri"]]
            guard let url=sources.compactMap({$0 as? String}).compactMap(Self.imageURL).first else{continue}
            var score:Int64=sameID ? 100000 : 0
            if matched != nil {score+=10000}
            if song==full {score+=5000}
            if performer==names {score+=3000}
            score-=min(gap,3000)
            if best == nil || score>best!.score {best=(url,score)}
        }
        return best?.url
    }
}

actor Covers {
    static let shared=Covers()
    private let network:URLSession
    private var cache:[CoverKey:CGImage]=[:]
    private var order:[CoverKey]=[]
    init() {
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false
        config.httpCookieStorage=nil
        config.urlCredentialStorage=nil
        config.urlCache=nil
        config.timeoutIntervalForResource=8
        network=URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }
    private func read(_ url:URL,cap:Int) async throws -> Data {
        try Task.checkCancellation()
        let (bytes,response)=try await network.bytes(from:url)
        guard let http=response as? HTTPURLResponse,http.statusCode==200,
              http.expectedContentLength<=cap else{throw URLError(.badServerResponse)}
        var data=Data()
        data.reserveCapacity(32768)
        for try await byte in bytes {
            guard data.count<cap else{throw URLError(.dataLengthExceedsMaximum)}
            data.append(byte)
        }
        return data
    }
    static func thumbnail(_ data:Data)->CGImage? {
        guard let source=CGImageSourceCreateWithData(data as CFData,nil),
              let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w=props[kCGImagePropertyPixelWidth] as? Int,let h=props[kCGImagePropertyPixelHeight] as? Int,
              (32...1024).contains(w),(32...1024).contains(h) else{return nil}
        let opts:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceThumbnailMaxPixelSize:100,kCGImageSourceShouldCacheImmediately:true]
        return CGImageSourceCreateThumbnailAtIndex(source,0,opts as CFDictionary)
    }
    func image(_ key:CoverKey) async -> CGImage? {
        if let hit=cache[key] {return hit}
        do {
            guard let request=key.query,
                  let url=key.select(try await read(request,cap:1_500_000)),
                  let cg=Self.thumbnail(try await read(url,cap:350_000)) else{return nil}
            try Task.checkCancellation()
            if cache[key]==nil {order.append(key)}
            cache[key]=cg
            if order.count>24 {cache.removeValue(forKey:order.removeFirst())}
            return cg
        } catch {return nil}
    }
}

// Deliberately small TTML subset: timed paragraphs with timed text spans.
// Reject DTDs before constructing XMLParser. No remote entities or resources.
final class TimedTextReader:NSObject,XMLParserDelegate {
    private var stack=[String]()
    private var rows=[Lyric]()
    private var pieces=[Piece]()
    private var backing=[Piece]()
    private var inBacking=false
    private(set) var bodyDuration:Double?
    private var paragraph:(Double,Double)?
    private var segment:(Double,Double)?
    private var text=""
    private var space=false
    private var invalid=false
    private var count=0
    private var lastEnd=0.0
    private var seenBody=false
    static func seconds(_ raw:String?)->Double? {
        guard var value=raw,!value.isEmpty,value.count<=20 else{return nil}
        var factor=1.0
        if value.hasSuffix("ms") {value.removeLast(2);factor=0.001}
        else if value.hasSuffix("s") {value.removeLast()}
        let fields=value.components(separatedBy:":")
        guard (1...3).contains(fields.count),factor==1 || fields.count==1 else{return nil}
        var result=0.0
        for (i,f) in fields.enumerated() {
            guard !f.isEmpty,f.utf8.allSatisfy({(48...57).contains($0) || $0==46}),
                  i==fields.count-1 || !f.contains("."),let n=Double(f),n.isFinite,
                  i==0 || n<60 else{return nil}
            result=result*60+n
        }
        let seconds=result*factor
        return seconds<=86400 ? seconds : nil
    }
    func read(_ xml:String)->(rows:[Lyric],end:Double,count:Int)? {
        guard xml.utf8.count<=480000,!xml.contains("<!"),!xml.utf8.contains(0) else{return nil}
        let parser=XMLParser(data:Data(xml.utf8))
        parser.delegate=self
        parser.shouldResolveExternalEntities=false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces=true
        guard parser.parse(),parser.parserError==nil,!invalid,seenBody,stack.isEmpty,!rows.isEmpty else{return nil}
        return (rows,lastEnd,count)
    }
    private func reject(_ parser:XMLParser) {invalid=true;parser.abortParsing()}
    func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes a:[String:String]) {
        guard stack.count<12,a.count<32,!Task.isCancelled else{return reject(parser)}
        let parent=stack.last
        stack.append(name)
        if stack.count==1 {
            guard name=="tt",a["ttp:timeBase"]==nil || a["ttp:timeBase"]=="media" else{return reject(parser)}
            return
        }
        if stack[1]=="head" {return}
        if name=="body",parent=="tt",!seenBody {
            if let raw=a["dur"] {
                guard let length=Self.seconds(raw),length>0 else{return reject(parser)}
                bodyDuration=length
            }
            guard a["timeContainer"]==nil,a["begin"]==nil else{return reject(parser)}
            seenBody=true;return
        }
        guard !a.keys.contains(where:{$0=="dur" || $0=="timeContainer" || $0=="repeatCount"}) else{return reject(parser)}
        if name=="div",parent=="body" || parent=="div" {
            if a["begin"] != nil || a["end"] != nil {reject(parser)}
            return
        }
        if name=="span",parent=="p",a.contains(where:{$0.key.split(separator:":").last=="role" && $0.value=="x-bg"}) {
            guard backing.isEmpty,!inBacking,a["begin"]==nil,a["end"]==nil else{return reject(parser)}
            inBacking=true;space=false;return
        }
        guard let start=Self.seconds(a["begin"]),let end=Self.seconds(a["end"]),end>start else{return reject(parser)}
        if name=="p",parent=="div" || parent=="body" {
            guard rows.count<1500,rows.last.map({start>$0.at}) ?? true else{return reject(parser)}
            paragraph=(start,end);pieces=[];backing=[];space=false
        } else if name=="span",(parent=="p" || (inBacking && parent=="span" && segment==nil)),let (lo,hi)=paragraph {
            let previous=inBacking ? backing.last : pieces.last
            guard start>=lo-0.05,end<=hi+0.05,previous.map({start >= $0.at && end >= ($0.until ?? 0)}) ?? true,
                  count<8000,pieces.count+backing.count<160 else{return reject(parser)}
            segment=(start,end);text=""
        } else {reject(parser)}
    }
    func parser(_ parser:XMLParser,foundCharacters string:String) {
        if stack.count>1,stack[1]=="head" {return}
        if segment != nil {
            text+=string
            if text.utf8.count>1500 {reject(parser)}
        } else if !string.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {reject(parser)}
        else if paragraph != nil,!(inBacking ? backing : pieces).isEmpty,!string.contains("\n") {space=true}
    }
    func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
        guard stack.last==name else{return reject(parser)}
        defer {stack.removeLast()}
        if stack.count>1,stack[1]=="head" {return}
        if name=="span",let (start,end)=segment {
            let word=text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !word.isEmpty else{return reject(parser)}
            let joined = !(inBacking ? backing : pieces).isEmpty && !space && text.first?.isWhitespace != true
            let piece=Piece(at:start,text:word,until:end,joined:joined)
            if inBacking {backing.append(piece)} else {pieces.append(piece)}
            count+=1;space=text.last?.isWhitespace==true;segment=nil
        }
        else if name=="span",inBacking {
            guard !backing.isEmpty else{return reject(parser)}
            inBacking=false;space=true
        }
        if name=="p",let (begin,end)=paragraph {
            guard let first=pieces.first,let last=pieces.last,let leadEnd=last.until else{return reject(parser)}
            let finish=max(leadEnd,backing.last?.until ?? 0)
            guard
                  abs(first.at-begin)<1.5,finish<=end+0.05,finish>lastEnd else{return reject(parser)}
            let line=pieces.map{($0.joined ? "" : " ")+$0.text}.joined().trimmingCharacters(in:.whitespaces)
            guard line.utf8.count<=2400 else{return reject(parser)}
            rows.append(Lyric(id:rows.count,at:begin,text:line,pieces:pieces,backing:backing))
            lastEnd=finish;paragraph=nil
        }
    }
}

struct UnisonQuery:Hashable,Sendable {
    let song:String,artist:String,album:String,durationMs:Int64
    var duration:Int {Int((Double(durationMs)/1000).rounded())}
    init?(_ s:YandexState) {
        guard (10000...7_200_000).contains(s.durationMs),
              !Match.norm(s.title).isEmpty,!Match.norm(s.artist).isEmpty,
              [s.title,s.artist,s.album ?? ""].allSatisfy({$0.utf8.count<=512 && $0.rangeOfCharacter(from:.controlCharacters)==nil}) else{return nil}
        song=s.title;artist=s.artist;album=s.album ?? "";durationMs=s.durationMs
    }
    static func credits(_ s:String)->[String] {
        s.components(separatedBy:",").map(Match.norm).sorted()
    }
    struct Envelope:Decodable {
        let success:Bool
        let data:Entry?
    }
    struct Entry:Decodable {
        struct Submitter:Decodable {let displayName:String,keyId:String}
        let song:String,artist:String,album:String?,format:String,syncType:String,confidence:String
        let videoId:String,submitter:Submitter,lyrics:String
        let duration:Double?,durationMs:Double?,hidden:Bool?
    }
    static func validKey(_ s:String)->Bool {
        (1...128).contains(s.utf8.count) && s.utf8.allSatisfy({(48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0==45 || $0==95})
    }
    func validate(_ body:Data)->UnisonSong? {
        guard body.count<=600000,!Task.isCancelled,
              let envelope=try? JSONDecoder().decode(Envelope.self,from:body),
              envelope.success,let item=envelope.data,
              item.hidden != true,item.format=="ttml",item.syncType=="richsync",
              ["high","medium"].contains(item.confidence),
              Match.norm(item.song)==Match.norm(song),
              !Self.credits(artist).contains(""),Self.credits(item.artist)==Self.credits(artist),
              album.isEmpty || (!Match.norm(album).isEmpty && Match.norm(item.album ?? "")==Match.norm(album)),
              item.videoId.count==11,Self.validKey(item.videoId),Self.validKey(item.submitter.keyId),
              !item.submitter.displayName.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              item.submitter.displayName.count<=128,item.submitter.displayName.rangeOfCharacter(from:.controlCharacters)==nil,
              let track=URL(string:"https://unison.betterlyrics.org/song/"+item.videoId),
              let author=URL(string:"https://unison.betterlyrics.org/curator/"+item.submitter.keyId) else{return nil}
        let seconds=Double(durationMs)/1000
        let lengths=[item.duration,item.durationMs.map{$0/1000}].compactMap{$0}
        let reader=TimedTextReader()
        guard lengths.allSatisfy({$0.isFinite && abs($0-seconds)<=1.2}),
              let parsed=reader.read(item.lyrics),
              reader.bodyDuration.map({abs($0-seconds)<=1.2 && parsed.end<=$0+0.1}) ?? true,
              parsed.end<=seconds+1.2,parsed.end<=Double(duration)+1.2 else{return nil}
        if lengths.isEmpty {
            let tail=min(15.0,seconds*0.10)
            guard abs(Double(duration)-seconds)<=0.501,
                  Double(duration)-parsed.end<=tail,seconds-parsed.end<=tail else{return nil}
        }
        let credit=UnisonCredit(track:track,author:author,name:item.submitter.displayName)
        return UnisonSong(rows:parsed.rows,credit:credit,count:parsed.count,end:parsed.end)
    }
}
struct UnisonCredit:Sendable {
    let track:URL,author:URL,name:String
}
struct UnisonSong:Sendable {
    let rows:[Lyric],credit:UnisonCredit,count:Int,end:Double
}

extension UnisonQuery {
    var url:URL? {
        var address=URLComponents(string:"https://unison.betterlyrics.org/lyrics")
        var items=[URLQueryItem(name:"song",value:song),URLQueryItem(name:"artist",value:artist)]
        if !album.isEmpty {items.append(URLQueryItem(name:"album",value:album))}
        items.append(URLQueryItem(name:"duration",value:String(duration)))
        address?.queryItems=items
        if let raw=address?.percentEncodedQuery {address?.percentEncodedQuery=raw.replacingOccurrences(of:"+",with:"%2B")}
        return address?.url
    }
    static let session:URLSession = {
        let config=URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies=false;config.httpCookieStorage=nil
        config.urlCredentialStorage=nil;config.urlCache=nil
        config.timeoutIntervalForRequest=4;config.timeoutIntervalForResource=5
        config.waitsForConnectivity=false
        return URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }()
    func lookup() async ->UnisonSong? {
        guard let url,!Task.isCancelled else{return nil}
        do {
            var request=URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:4)
            request.httpShouldHandleCookies=false
            request.setValue("application/json",forHTTPHeaderField:"Accept")
            request.setValue("KaraokePanel/0.7",forHTTPHeaderField:"User-Agent")
            let (bytes,response)=try await Self.session.bytes(for:request)
            defer {bytes.task.cancel()}
            guard let http=response as? HTTPURLResponse,http.statusCode==200,
                  http.expectedContentLength<=600000,!Task.isCancelled else{return nil}
            var data=Data()
            data.reserveCapacity(32768)
            for try await byte in bytes {
                guard data.count<600000,!Task.isCancelled else{return nil}
                data.append(byte)
            }
            return validate(data)
        } catch {return nil}
    }
}

enum UnisonTests {
    @MainActor static func run(_ fixture:String?) {
        func check(_ value:Bool,_ line:Int = #line) {
            if !value {print("FAIL: Unison test at",line);exit(30)}
        }
        let state=YandexState(title:"ДИНАСТИЯ",artist:"VILLIAN, madk1d",trackId:"do-not-send",album:"Красивое Зло",playing:false,positionKnown:false,durationMs:150000,positionMs:0,atUnixMs:1)
        let query=UnisonQuery(state)!
        check(URLComponents(url:query.url!,resolvingAgainstBaseURL:false)?.queryItems?.map(\.name)==["song","artist","album","duration"])
        check(!query.url!.absoluteString.contains(state.trackId))
        check(UnisonQuery.session.configuration.httpCookieStorage==nil && UnisonQuery.session.configuration.urlCredentialStorage==nil)
        let xml=#"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="00:02.30" end="4s"><span begin="2.3s" end="2.7s">О</span><span begin="2700ms" end="3s">дин</span> <span begin="3s" end="4s">два</span></p><p begin="02:25.123" end="02:26.456"><span begin="145.123s" end="146.456s">Три</span></p></div></body></tt>"#
        let row:[String:Any]=["song":state.title,"artist":"madk1d, VILLIAN","album":state.album!,"lyrics":xml,"videoId":"p-LBiCtzXu0","syncType":"richsync","confidence":"medium","format":"ttml","submitter":["keyId":"author_1","displayName":"Test"]]
        func parse(_ changes:[String:Any])->UnisonSong? {
            let data=try! JSONSerialization.data(withJSONObject:["success":true,"data":row.merging(changes){_,n in n}])
            return query.validate(data)
        }
        let sample=parse([:])
        check(sample?.rows.count==2 && sample?.count==4)
        check(sample?.rows.first?.text=="Один два")
        check(sample?.rows.first?.pieces[1].at==2.7 && sample?.rows.last?.pieces.last?.until==146.456)
        check(sample?.credit.author.lastPathComponent=="author_1")
        check(parse(["duration":150]) != nil)
        for bad in ["VILLIAN","madk1d","VILLIAN, подмена","VILLIAN, madk1d, ещё","VILLIAN madk1d"] {check(parse(["artist":bad])==nil)}
        for bad:[String:Any] in [["album":"Сборник"],["album":NSNull()],["duration":180],["durationMs":152000],["song":"Династия (live)"],["format":"plain"],["confidence":"low"],["videoId":"../insecure"],["submitter":["keyId":"../x","displayName":"Test"]]] {check(parse(bad)==nil)}
        let short=xml.replacingOccurrences(of:"145.123",with:"123.123").replacingOccurrences(of:"146.456",with:"124.456").replacingOccurrences(of:"02:25.",with:"02:03.").replacingOccurrences(of:"02:26.",with:"02:04.")
        for bad in [short,"<!DOCTYPE tt [<!ENTITY x SYSTEM 'file:///nonexistent'>]>"+xml,xml.replacingOccurrences(of:"2.3s",with:"25f"),xml.replacingOccurrences(of:"2.7s",with:"1.3s"),xml.replacingOccurrences(of:"<span ",with:"<br "),xml.replacingOccurrences(of:"146.456s",with:"161s"),String(xml.dropLast(10))] {check(parse(["lyrics":bad])==nil)}
        print("PASS: strict metadata, all artists, TTML, timestamps, rejection cases and credits")
        if let fixture {
            guard let body=try? Data(contentsOf:URL(fileURLWithPath:fixture)),let result=query.validate(body),
                  result.credit.track.lastPathComponent=="p-LBiCtzXu0",result.count==393,result.rows.count==44,
                  result.rows.reduce(0,{$0+$1.pieces.count+$1.backing.count})==393,
                  result.rows.filter({!$0.backing.isEmpty}).count==6,
                  abs(result.end-148.842)<0.001,result.credit.name=="PARADISE" else{print("FAIL: public fixture");exit(31)}
            let player=Player()
            player.applyUnison(result,for:state)
            check(player.lines.count==44 && player.estimated.isEmpty)
            check(player.unisonCredit?.author==result.credit.author && player.unisonCredit?.track==result.credit.track)
            check(LRC.active(player.lines,4.024)==nil && LRC.active(player.lines,4.025)==0)
            check(LRC.active(player.lines,147)==43)
            check(player.lines.allSatisfy{!$0.pieces.isEmpty && ($0.pieces+$0.backing).allSatisfy{$0.until != nil}})
            player.activate("[00:01.00]Тест",name:"Тест",duration:20)
            check(player.unisonCredit==nil)
            print("PASS: rendered model, explicit timing and attribution reset")
            print("PASS: public fixture",result.credit.track.lastPathComponent,"rows",result.rows.count,"timed spans",result.count,"last seconds",result.end,"credit",result.credit.author.absoluteString)
        }
    }
}

@MainActor final class Player: ObservableObject {
    @Published var unisonCredit:UnisonCredit?
    @Published var lines:[Lyric]=[] {didSet {unisonCredit=nil}}
    func applyUnison(_ song:UnisonSong,for state:YandexState) {
        estimated=[:];candidates=[];plainText="";plainLabel=""
        lines=song.rows;unisonCredit=song.credit
        resolvedKey=state.key;edit=false
        syncStatus=state.playing ? "Синхро с Яндекс Музыкой" : "Яндекс Музыка на паузе"
    }
    @Published var estimated:[Int:[Piece]]=[:]
    @Published var plainText=""
    @Published var plainLabel=""
    @Published var showPaste=false
    @Published var showOptions=false
    @Published var showDelay=false
    @Published var draft=""
    @Published var candidates:[Hit]=[]
    @Published var position=0.0
    @Published var limit=240.0
    @Published var shift=(UserDefaults.standard.object(forKey:"LyricBias") as? Double) ?? -0.22 { didSet { UserDefaults.standard.set(shift,forKey:"LyricBias") } }
    @Published var running=false
    @Published var title=""
    @Published var artist=""
    @Published var track=""
    @Published var note="Включи трек в Яндекс Музыке. Импорт .lrc доступен в меню."
    @Published var loading=false
    @Published var floating=false
    @Published var importing=false
    @Published var edit=true
    @Published var automatic=true
    @Published var actionNote=""
    @Published var actualPlaying=false
    @Published var requestedPlaying:Bool?
    private(set) var seekCue:SeekCue?
    @Published var requestedPosition:Double?
    func highlightTime(for row:Lyric,until next:Double)->Double {
        guard let cue=seekCue,cue.line==row.at else{return lyricsPosition+shift}
        return cue.sample(actual:position,pending:requestedPosition,shift:shift,
                          playing:displayedPlaying,paint:presentedAt,next:next)
    }
    @Published var scrubPreview:Double?
    @Published private(set) var followEpoch=0
    var displayedPlaying:Bool {automatic ? (requestedPlaying ?? actualPlaying) : running}
    var lyricsPosition:Double {requestedPosition ?? position}
    var displayedPosition:Double {scrubPreview ?? lyricsPosition}
    var canScrub:Bool {
        if !automatic {return !lines.isEmpty}
        guard let s=snapshot,lastKey==s.key else{return false}
        return s.durationMs>0 && !s.title.isEmpty
    }
    @Published var wideWindow=false
    @Published private(set) var spotify=false
    func configurePreviewPlayer(_ on:Bool) {spotify=on}
    private var spotifyReadAt:Double = 0
    private var spotifyReading=false
    private var spotifyDenied=false
    private var sourceEpoch=0
    func selectSpotify(_ on:Bool) {
        guard spotify != on || spotifyDenied else{return}
        sourceEpoch &+= 1;spotify=on;spotifyReading=false;spotifyDenied=false;spotifyReadAt=0
        commandPending=nil;clearRequestedControl();sendingCommand=false;actionNote=""
        serial+=1;searchTask?.cancel();loading=false;lastKey="";resolvedKey="";lines=[];candidates=[]
        plainText="";plainLabel="";track="";title="";artist="";position=0;actualPlaying=false
        snapshot=nil;followEpoch &+= 1
        enableFollow(true)
    }
    private func scanSpotify(_ mono:Double) {
        guard !spotifyReading,!sendingCommand,!spotifyDenied,mono-spotifyReadAt>1.45 else{return}
        spotifyReadAt=mono
        guard !NSRunningApplication.runningApplications(withBundleIdentifier:"com.spotify.client").isEmpty else{snapshot=nil;return}
        let generation=sourceEpoch
        spotifyReading=true
        Task {
            let result=await Task.detached(priority:.utility) { () -> (YandexState?,Bool) in
                do { let raw=try SpotifyBridge.run(["read"]);return (SpotifyBridge.snapshot(raw,now:Date().timeIntervalSince1970),false) }
                catch SpotifyBridge.Failure.permission {return (nil,true)}
                catch {return (nil,false)}
            }.value
            guard spotify,generation==sourceEpoch else{return}
            spotifyReading=false
            if result.1 {spotifyDenied=true;snapshot=nil}
            else if let value=result.0 {snapshot=value}
        }
    }
    private var commandPending:(kind:String, track:String, target:Double, from:Double, at:Double)?

    @Published var sendingCommand=false
    func userToggle() {
        if !automatic {toggle();return}
        guard let s=snapshot, !s.title.isEmpty,
              abs(Date().timeIntervalSince1970-Double(s.atUnixMs)/1000)<5 else{
            actionNote=spotify ? "Открой трек в Spotify." : "Открой трек в Яндекс Музыке.";return
        }
        forwardCommand(s,target:nil,play:!displayedPlaying)
    }
    func userSeek(_ t:Double) {
        if !automatic {
            followEpoch &+= 1
            seek(max(0,t-shift+0.035))
            return
        }
        guard let s=snapshot, resolvedKey==s.key,
              let seconds=LineSeek.position(t,shift:shift,track:s,now:Date().timeIntervalSince1970) else{
            actionNote="Этот текст ещё не привязан к текущему треку.";return
        }
        forwardCommand(s,target:seconds,line:t)
    }
    func scrubTo(_ t:Double) {
        scrubPreview=nil
        if !automatic {seek(t);return}
        guard let s=snapshot,s.key==lastKey,t.isFinite,s.durationMs>0,
              abs(Date().timeIntervalSince1970-Double(s.atUnixMs)/1000)<5 else{
            actionNote=spotify ? "Открой трек в Spotify." : "Открой трек в Яндекс Музыке.";return
        }
        forwardCommand(s,target:min(max(0,Double(s.durationMs)/1000-0.1),max(0,t)))
    }
    private func clearRequestedControl() {
        seekCue=nil;requestedPlaying=nil;requestedPosition=nil
    }
    private func forwardCommand(_ s:YandexState,target:Double?,play:Bool?=nil,line:Double?=nil) {
        guard !sendingCommand else{return}
        if commandPending != nil {commandPending=nil}
        let start=Date().timeIntervalSince1970,from=position
        let op=target != nil ? "seek" : ((play ?? !s.playing) ? "play" : "pause")
        clearRequestedControl()
        if let target {
            if let line {seekCue=SeekCue(line:line,issued:ProcessInfo.processInfo.systemUptime)}
            requestedPosition=target;followEpoch &+= 1
        } else {requestedPlaying=op=="play"}
        sendingCommand=true; actionNote=target != nil ? "Перематываю…" : ""
        let useSpotify=spotify, generation=sourceEpoch
        Task {
            let error=await Task.detached(priority:.utility) { () -> String? in
                do {
                    if useSpotify {
                        try SpotifyBridge.command(op,track:s,target:target)
                        return nil
                    }
                    if try !MusicTransport.send(op,for:s,to:target) {
                        if target != nil {return "Перемотка недоступна: нет связи с плеером."}
                        if (op=="play") == s.playing {return "Жду подтверждения плеера."}
                        try YandexControls.toggle(playing:s.playing,duration:Double(s.durationMs)/1000)
                    }
                    return nil
                } catch SpotifyBridge.Failure.permission {return "Разреши Spotify в macOS → Конфиденциальность → Автоматизация."}
                catch {return useSpotify ? "Spotify не принял команду." : ((error as? YandexControls.Failure)?.rawValue ?? YandexControls.Failure.rejected.rawValue)}
            }.value
            guard generation==sourceEpoch else{return}
            sendingCommand=false
            if useSpotify {spotifyReadAt=0}
            guard lastKey==s.key else {clearRequestedControl();actionNote="Трек уже сменился.";return}
            if let error {clearRequestedControl();actionNote=error;return}
            commandPending=(target == nil ? "play" : "seek",s.key,target ?? (op=="play" ? 1 : 0),from,start)
            scanAfterControl(nonce:start)
        }
    }
    // Briefly sample faster after a user action, not while sitting idle.
    private func scanAfterControl(nonce:Double) {
        Task { @MainActor [weak self] in
            for _ in 0..<18 {
                try? await Task.sleep(nanoseconds:140_000_000)
                guard let self, self.commandPending?.at==nonce,!self.sleepMode else{return}
                self.lastRead=0
                self.tickYandex()
            }
        }
    }
    @Published var syncStatus="Яндекс Музыка не подключена"
    private var followTimer:Timer?
    private var playbackWatch:DispatchSourceFileSystemObject?
    private var snapshot:YandexState?
    var hasFreshPlayback:Bool {
        guard let s=snapshot else{return false}
        let age=Date().timeIntervalSince1970-Double(s.atUnixMs)/1000
        return age >= -0.5 && age<5
    }
    var coverKey:CoverKey? {
        guard automatic,let state=snapshot,state.key==lastKey,!track.isEmpty else{return nil}
        return CoverKey(state)
    }
    private var lastKey=""
    private var resolvedKey=""
    private var missingSince=0.0
    private var cache:[String:Hit]=[:]
    private var cacheOrder:[String]=[]
    private var lastRead:Double=0
    private var lastPaint:Double=0
    private(set) var presentedAt=ProcessInfo.processInfo.systemUptime
    private var paintedTimestamp:Int64 = -1
    private var pausePosition=PausePosition()
    private let playbackURL=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("local.ivan.karaokepanel/playback.json")
    private func watchPlayback() {
        guard playbackWatch==nil,automatic,!sleepMode,!spotify else{return}
        let parent=playbackURL.deletingLastPathComponent()
        var st=stat()
        guard lstat(parent.path,&st)==0,(st.st_mode&S_IFMT)==S_IFDIR,
              st.st_uid==getuid(),st.st_mode&0o077==0 else{return}
        let fd=open(parent.path,O_EVTONLY|O_NOFOLLOW)
        guard fd>=0 else{return}
        let source=DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,eventMask:[.write,.rename,.delete],queue:.main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self,!self.sleepMode,self.automatic else{return}
                self.lastRead=0
                self.tickYandex()
            }
        }
        source.setCancelHandler { _=close(fd) }
        playbackWatch=source
        source.resume()
    }
    private func stopWatchingPlayback() {
        playbackWatch?.cancel();playbackWatch=nil
    }
    func enableFollow(_ on:Bool) {
        automatic=on
        // Autoplay is enabled on every launch; no stale preference.
        followTimer?.invalidate();followTimer=nil; lastRead=0
        if !on {stopWatchingPlayback();searchTask?.cancel(); serial+=1; loading=false; snapshot=nil; lastKey=""; resolvedKey=""; syncStatus="Ручной режим";return}
        stop(); sleepMode=false; lastPaint=0; paintedTimestamp = -1;pausePosition.reset()
        if spotify {stopWatchingPlayback()} else {OriginalVersions.startHiddenIfConfigured();watchPlayback()}
        tickYandex()
        runFollowTimer()
    }
    private var scanInterval:Double=0
    private var sleepMode=false
    func suspendRendering() {
        sleepMode=true
        stopWatchingPlayback()
        scanInterval=0;followTimer?.invalidate();followTimer=nil
        timer?.invalidate();timer=nil;running=false
    }
    func wakeRendering() {
        guard sleepMode else {return}
        sleepMode=false;lastRead=0
        if automatic {watchPlayback();tickYandex();runFollowTimer()}
    }
    private func runFollowTimer() {
        guard automatic,!sleepMode else{return}
        let cadence=actualPlaying ? 0.19 : 0.58
        if followTimer != nil && scanInterval==cadence {return}
        scanInterval=cadence; followTimer?.invalidate()
        followTimer=Timer.scheduledTimer(withTimeInterval:cadence,repeats:true) { [weak self] _ in
            Task { @MainActor in if let self,self.automatic,!self.sleepMode {self.tickYandex()} }
        }
        followTimer?.tolerance=cadence*0.15
        if let followTimer {RunLoop.main.add(followTimer,forMode:.common)}
    }
    func tickYandex() {
        let mono=ProcessInfo.processInfo.systemUptime
        let now=Date().timeIntervalSince1970
        if spotify {
            scanSpotify(mono)
            if let snapshot,now-Double(snapshot.atUnixMs)/1000>5 {self.snapshot=nil}
        } else if mono-lastRead>0.24 {
            if playbackWatch==nil {watchPlayback()}
            lastRead=mono
            var info=stat()
            if lstat(playbackURL.path,&info)==0, (info.st_mode & S_IFMT)==S_IFREG,
                info.st_uid==getuid(),info.st_mode & 0o077==0,info.st_size < 4096,
                let b=try? Data(contentsOf:playbackURL),let state=try? JSONDecoder().decode(YandexState.self,from:b),
                now-Double(state.atUnixMs)/1000 <= 5, now-Double(state.atUnixMs)/1000 >= -0.5 {
                snapshot=state
            } else {snapshot=nil}
        }
        guard let s=snapshot,!s.title.isEmpty else {
            if missingSince==0 {missingSince=mono}
            if mono-missingSince>0.45 {
                let waiting = spotify ? (spotifyDenied ? "Разреши Spotify в настройках macOS → Автоматизация" : "Жду трек из Spotify") : "Жду трек из Яндекс Музыки"
                if syncStatus != waiting {syncStatus=waiting}
                if !lastKey.isEmpty {serial+=1;searchTask?.cancel();loading=false;lastKey="";resolvedKey="";lines=[];candidates=[];plainText="";plainLabel="";track="";position=0;actualPlaying=false;runFollowTimer()}
            }
            return
        }
        missingSince=0
        if actualPlaying != s.playing {actualPlaying=s.playing;runFollowTimer()}
        var confirmedSeek=false
        if let c=commandPending {
            if s.key != c.track {
                commandPending=nil;clearRequestedControl();actionNote="Трек уже сменился."
            } else if Double(s.atUnixMs)/1000 > c.at {
                let t=Double(s.positionMs)/1000, since=Double(s.atUnixMs)/1000-c.at
                let confirmed=c.kind=="play" ? s.playing == (c.target>0)
                    : s.positionKnown && t>=c.target-0.60 && t<=c.target+(s.playing ? max(0,since) : 0)+0.65 &&
                      (abs(c.target-c.from)<1.50 || abs(t-c.from)>1.10)
                if confirmed {confirmedSeek=c.kind=="seek";commandPending=nil;clearRequestedControl();actionNote=""}
            }
            if commandPending != nil, now-c.at>5 {
                commandPending=nil;clearRequestedControl();actionNote=spotify ? "Spotify не подтвердил действие." : "Яндекс Музыка не подтвердила действие."
            }
        }
        if s.key != lastKey {
            serial+=1;searchTask?.cancel();loading=false
            limit=max(1,Double(s.durationMs)/1000); lastKey=s.key;resolvedKey=""; lastPaint=0; paintedTimestamp = -1; lines=[]; candidates=[];plainText="";plainLabel="";position=0;track=s.title + " · " + s.artist
            title=s.title;artist=s.artist
            searchDuration=0;searchAlbum="";pausePosition.reset()
            if !s.artist.isEmpty,s.durationMs>0 {
                if let hit=cache[s.key],Match.confidence(hit,s) != nil {
                    searchDuration=s.durationMs;searchAlbum=Match.norm(s.album ?? "");useAuto(hit,source:s)
                } else {fetchAuto(s)}
            } else {syncStatus="Яндекс Музыка ещё не передала версию трека"}
        } else if !s.artist.isEmpty,s.durationMs>0 {
            let newLimit=max(1,Double(s.durationMs)/1000)
            if abs(limit-newLimit)>0.05 {limit=newLimit}
            if plainText.isEmpty && Match.metadataChanged(duration:searchDuration,album:searchAlbum,now:s) {
                resolvedKey="";lines=[];candidates=[]
                fetchAuto(s)
            }
        }
        if requestedPlaying==false && s.playing {return}
        if let t=s.time(at:now) {
            let safePosition=pausePosition.target(t,previous:position,playing:s.playing,confirmedSeek:confirmedSeek)
            let clockTarget=resolvedKey==s.key || !plainText.isEmpty || lines.isEmpty ? safePosition : position
            let next=ReadClock.presented(previous:position,target:clockTarget,elapsed:lastPaint>0 ? mono-lastPaint : 0,playing:s.playing,freshSample:paintedTimestamp != s.atUnixMs)
            lastPaint=mono; paintedTimestamp=s.atUnixMs
            presentedAt=mono; let clamped=min(limit,max(0,next))
            if abs(position-clamped)>0.006 {position=clamped}
            if resolvedKey==s.key {
                let status=spotify ? (s.playing ? "Синхро со Spotify" : "Spotify на паузе") : (s.playing ? "Синхро с Яндекс Музыкой" : "Яндекс Музыка на паузе")
                if syncStatus != status {syncStatus=status}
            }
        } else if resolvedKey==s.key && syncStatus != "Жду позицию от плеера" {
            syncStatus="Жду позицию от плеера"
        }
    }
    func useAuto(_ h:Hit,source s:YandexState) {
        activate(h.timed,name:s.title+" · "+s.artist,duration:Double(s.durationMs)/1000)
        if !lines.isEmpty {resolvedKey=s.key; edit=false}
    }
    func choose(_ h:Hit) {
        if automatic,let s=snapshot {
            useAuto(h,source:s)
        } else {
            activate(h.timed,name:h.trackName+" · "+h.artistName,duration:h.duration)
            if !lines.isEmpty {edit=false}
        }
    }

    func importFromGeniusBrowser() {
        guard let s=snapshot,lastKey==s.key,
              let raw=NSPasteboard.general.string(forType:.string),
              let lyrics=BrowserLyrics.check(raw,title:s.title,artist:s.artist,now:Date().timeIntervalSince1970) else {
            actionNote="В буфере нет текста Genius для текущего трека. Скопируй его расширением ещё раз.";return
        }
        serial+=1; searchTask?.cancel();loading=false;lines=[];candidates=[]
        plainText=lyrics.lyrics;plainLabel="Genius";syncStatus="Genius · без таймингов";actionNote=""
    }
    func pasteLyrics() {
        let t=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !t.isEmpty,t.count<35_000 else {return}
        serial+=1; searchTask?.cancel();loading=false;lines=[];candidates=[]
        plainText=t;plainLabel="Обычный текст";syncStatus="Текст без таймингов";showPaste=false;draft=""
    }
    private var unisonCache:[UnisonQuery:UnisonSong]=[:]
    private var unisonOrder=[UnisonQuery]()
    private func tryUnison(_ s:YandexState,job:Int) async ->Bool {
        guard job==serial,!Task.isCancelled,lastKey==s.key,let query=UnisonQuery(s) else{return false}
        if let hit=unisonCache[query] {applyUnison(hit,for:s);return true}
        syncStatus="Ищу тайминги в Unison…"
        guard let song=await query.lookup(),job==serial,!Task.isCancelled,lastKey==s.key,
              let current=snapshot,UnisonQuery(current)==query else{return false}
        if unisonCache[query]==nil {unisonOrder.append(query)}
        unisonCache[query]=song
        if unisonOrder.count>8 {unisonCache.removeValue(forKey:unisonOrder.removeFirst())}
        applyUnison(song,for:s)
        return true
    }

    func plainFallback(_ s:YandexState, job:Int, lr:[Hit]) async {
        guard job==serial,!Task.isCancelled,lastKey==s.key else{return}
        if await tryUnison(s,job:job) {return}
        guard job==serial,!Task.isCancelled,lastKey==s.key else{return}
        syncStatus="Ищу обычный текст…"
        var message="Genius не открыл текст"
        if let search=PlainGenius.lookup(s.title,s.artist) {
            do {
                var request=URLRequest(url:search,timeoutInterval:7)
                request.setValue("KaraokePanel/0.5 (personal macOS companion)",forHTTPHeaderField:"User-Agent")
                let (data,response)=try await network.data(for:request)
                if (response as? HTTPURLResponse)?.statusCode==403 {
                    message="Genius недоступен с этой сети"
                } else if (response as? HTTPURLResponse)?.statusCode==200,data.count<2_000_000 {
                    message="Genius не нашёл точного совпадения"
                    if let address=try PlainGenius.select(data,title:s.title,artist:s.artist) {
                        message="Genius не отдал текст песни"
                        var pageRequest=URLRequest(url:address,timeoutInterval:8)
                        pageRequest.setValue("KaraokePanel/0.5 (personal macOS companion)",forHTTPHeaderField:"User-Agent")
                        let (body,page)=try await network.data(for:pageRequest)
                        if (page as? HTTPURLResponse)?.statusCode==403 { message="Genius недоступен с этой сети" }
                        if (page as? HTTPURLResponse)?.statusCode==200,body.count<4_000_000,
                           let html=String(data:body,encoding:.utf8),let lyrics=PlainGenius.parseHTML(html),
                           job==serial,!Task.isCancelled,lastKey==s.key {
                            plainText=lyrics;plainLabel="Genius";syncStatus="Genius · без таймингов";return
                        }
                    }
                }
            } catch is DecodingError {
                message="Не удалось разобрать ответ Genius"
            } catch {
                message="Нет ответа от Genius"
            }
        }
        guard job==serial,!Task.isCancelled,lastKey==s.key else{return}
        if let hit=lr.filter({Match.confidence($0,s) != nil && !($0.plainLyrics ?? "").isEmpty}).sorted(by:{(Match.confidence($0,s) ?? 100)<(Match.confidence($1,s) ?? 100)}).first,
           let lyrics=hit.plainLyrics,lyrics.count<35_000 {
            plainText=lyrics;plainLabel="LRCLIB";syncStatus="LRCLIB · без таймингов";return
        }
        if let address=VerifiedPage.match(s.title,s.artist) {
            do {
                var request=URLRequest(url:address,timeoutInterval:8)
                request.setValue("KaraokePanel/0.5 (personal macOS companion)",forHTTPHeaderField:"User-Agent")
                let (body,response)=try await network.data(for:request)
                if (response as? HTTPURLResponse)?.statusCode==200,body.count<500_000,
                   let html=String(data:body,encoding:.utf8),let lyrics=VerifiedPage.parse(html,title:address == VerifiedPage.oneCall ? "ONE CALL" : (address==VerifiedPage.face ? "Юморист" : "SOFIA")),
                   job==serial,!Task.isCancelled,lastKey==s.key {
                    plainText=lyrics;plainLabel="Pesni.net";syncStatus="Pesni.net · без таймингов";return
                }
            } catch {}
        }
        guard job==serial,!Task.isCancelled,lastKey==s.key else{return}
        note="Можно открыть Genius или вставить скопированный текст через меню."
        syncStatus=message
    }

    func fetchAuto(_ s:YandexState) {
        searchTask?.cancel();searchDuration=s.durationMs;searchAlbum=Match.norm(s.album ?? "")
        serial+=1; let job=serial
        loading=true; syncStatus="Ищу тайминги для этой версии…"; note="Сверяю исполнителя, название и длительность."
        searchTask=Task {
            defer {if job==serial {loading=false}}
            var request=URLRequest(url:URLs.search(s.title,s.artist),timeoutInterval:10)
            request.setValue("KaraokePanel/0.2 (personal macOS companion)",forHTTPHeaderField:"User-Agent")
            do {
                let (data,response)=try await network.data(for:request)
                guard !Task.isCancelled,job==serial,lastKey==s.key else{return}
                guard (response as? HTTPURLResponse)?.statusCode==200,data.count<5_000_000 else{throw URLError(.badServerResponse)}
                let raw=try JSONDecoder().decode([Hit].self,from:data).filter{$0.instrumental != true}
                let all=VerifiedPage.badLRCLib(s.title,s.artist) ? [] : raw
                let hits=all.filter{!$0.timed.isEmpty}
                let matching=hits.compactMap { h -> (Hit,Double)? in
                    guard let score=Match.confidence(h,s),
                          LRC.parse(h.timed).contains(where:{!$0.text.isEmpty}) else{return nil}
                    return (h,score)
                }.sorted {
                    if abs($0.1-$1.1)>0.20 {return $0.1<$1.1}
                    let a=LRC.parse($0.0.timed).contains{!$0.pieces.isEmpty},b=LRC.parse($1.0.timed).contains{!$0.pieces.isEmpty}
                    if a != b {return a}
                    if $0.1 != $1.1 {return $0.1<$1.1}
                    return $0.0.id<$1.0.id
                }
                let close=matching.dropFirst().first
                if let first=matching.first {
                    if let close,abs(close.1-first.1)<0.40,Match.norm(close.0.albumName ?? "") != Match.norm(first.0.albumName ?? ""),close.0.timed != first.0.timed {
                        candidates=Array(matching.prefix(8).map{$0.0})
                        syncStatus="Есть несколько версий"; note="Выбери нужный релиз один раз.";edit=true;return
                    }
                    if cache[s.key]==nil {cacheOrder.append(s.key)}
                    cache[s.key]=first.0
                    if cacheOrder.count>20 {cache.removeValue(forKey:cacheOrder.removeFirst())}
                    useAuto(first.0,source:s)
                } else {
                    await plainFallback(s,job:job,lr:all)
                }
            } catch {
                if !Task.isCancelled,job==serial {await plainFallback(s,job:job,lr:[])}
            }
        }
    }
    var started:Double=0, anchor:Double=0
    private var timer:Timer?
    private var searchTask:Task<Void,Never>?
    private var serial=0
    private var searchDuration:Int64=0
    private var searchAlbum:String=""
    private let network=URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)
    func update() {
        presentedAt=ProcessInfo.processInfo.systemUptime
        position=min(limit,anchor+max(0,presentedAt-started))
        if position>=limit { stop() }
    }
    func stop() { running=false; timer?.invalidate(); timer=nil }
    func toggle() {
        if running { update(); stop(); return }
        guard !lines.isEmpty else { return }
        if position>=limit {position=0}
        anchor=position; started=ProcessInfo.processInfo.systemUptime; running=true
        timer=Timer.scheduledTimer(withTimeInterval:0.19,repeats:true) { [weak self] _ in
            Task { @MainActor in if self?.running == true {self?.update()} }
        }
        if let timer {RunLoop.main.add(timer,forMode:.common)}
    }
    func seek(_ t:Double) {position=min(limit,max(0,t)); anchor=position; started=ProcessInfo.processInfo.systemUptime}
    func activate(_ raw:String,name:String,duration:Double?) {
        let data=LRC.parse(raw)
        guard !data.isEmpty else { note="В этой версии нет пригодных таймингов."; return }
        stop(); if !automatic {position=0}; plainText=""; plainLabel=""; estimated=[:]; candidates=[]; lines=data; track=name
        for i in data.indices where data[i].pieces.isEmpty && !data[i].text.isEmpty {
            let end=i+1 < data.count ? data[i+1].at : data[i].at+3
            estimated[i]=WordTiming.guess(data[i].text,after:data[i].at,before:end)
        }
        limit=max((data.last?.at ?? 0)+3,(duration ?? 0)>0 ? duration! : 0)
        note=""
    }
    func loadFile(_ url:URL) {
        serial += 1; searchTask?.cancel(); loading=false
        guard let values=try? url.resourceValues(forKeys:[.fileSizeKey]), let bytes=values.fileSize, bytes<1_000_000,
            let raw=try? String(contentsOf:url,encoding:.utf8) else {note="Нужен небольшой текстовый .lrc в UTF-8."; return}
        if automatic,let s=snapshot,!s.title.isEmpty {
            activate(raw,name:s.title+" · "+s.artist,duration:Double(s.durationMs)/1000)
            if !lines.isEmpty {resolvedKey=s.key;edit=false}
        } else {
            activate(raw,name:url.deletingPathExtension().lastPathComponent,duration:nil)
        }
    }
    func search() {
        if automatic {enableFollow(false)}
        let t=title.trimmingCharacters(in:.whitespacesAndNewlines), a=artist.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !t.isEmpty,!a.isEmpty else {note="Укажи название и исполнителя."; return}
        searchTask?.cancel(); serial+=1; let job=serial
        loading=true; candidates=[]; note="Ищу записи с таймингами…"
        searchTask=Task {
            defer {if job==serial {loading=false}}
            var req=URLRequest(url:URLs.search(t,a),timeoutInterval:10)
            req.setValue("KaraokePanel/0.1 (personal macOS companion)",forHTTPHeaderField:"User-Agent")
            do {
                let (data,response)=try await network.data(for:req)
                guard !Task.isCancelled,job==serial else {return}
                guard (response as? HTTPURLResponse)?.statusCode==200,data.count<5_000_000 else {note="LRCLIB сейчас не отвечает. Можно открыть Genius или загрузить .lrc."; return}
                let result=try JSONDecoder().decode([Hit].self,from:data)
                candidates=Array(result.filter{ $0.instrumental != true && !$0.timed.isEmpty }.prefix(15))
                note=candidates.isEmpty ? "Не нашёл тайминги. Genius откроется отдельно; для караоке можно импортировать .lrc." : "Выбери свою версию: сверь исполнителя, альбом и длительность."
            } catch {
                if !Task.isCancelled, job==serial {note="Не удалось загрузить результаты. Genius и локальные .lrc доступны отдельно."}
            }
        }
    }
}


struct WordFrames: PreferenceKey {
    static var defaultValue:[Int:Anchor<CGRect>] {[:]}
    static func reduce(value:inout [Int:Anchor<CGRect>],nextValue:()->[Int:Anchor<CGRect>]) {
        value.merge(nextValue(),uniquingKeysWith:{_,new in new})
    }
}
struct WordFlow: Layout {
    var joins:[Bool]=[]
    var centered=false
    var gap:CGFloat=8
    var lineGap:CGFloat=7
    func arrange(_ proposal:ProposedViewSize,_ subviews:Subviews)->(CGSize,[CGRect]) {
        guard !subviews.isEmpty else {return(.zero,[])}
        let w=max(1,proposal.width ?? 420); var x:CGFloat=0,y:CGFloat=0,h:CGFloat=0
        var arr:[CGRect]=[]
        let sizes=subviews.map{$0.sizeThatFits(.unspecified)}
        for (i,s) in subviews.enumerated() {
            let ideal=sizes[i]
            let follows = joins.indices.contains(i) && joins[i]
            if !follows && x>0 {
                var j=i+1,wordWidth=ideal.width
                while j<sizes.count && joins.indices.contains(j) && joins[j] {
                    wordWidth+=sizes[j].width;j+=1
                }
                if x+gap+wordWidth>w {x=0;y+=h+lineGap;h=0}
                else {x+=gap}
            }
            let z=ideal.width>w ? s.sizeThatFits(ProposedViewSize(width:w,height:nil)) : ideal
            if x>0 && x+z.width>w {x=0;y+=h+lineGap;h=0}
            arr.append(CGRect(x:x,y:y,width:z.width,height:z.height))
            x+=z.width;h=max(h,z.height)
        }
        if centered {
            var start=0
            while start<arr.count {
                var end=start+1
                while end<arr.count && arr[end].minY==arr[start].minY {end+=1}
                let delta=max(0,(w-arr[end-1].maxX)/2)
                for i in start..<end {arr[i].origin.x+=delta}
                start=end
            }
        }
        return(CGSize(width:w,height:y+h),arr)
    }
    func sizeThatFits(proposal:ProposedViewSize,subviews:Subviews,cache:inout ())->CGSize {arrange(proposal,subviews).0}
    func placeSubviews(in bounds:CGRect,proposal:ProposedViewSize,subviews:Subviews,cache:inout ()) {
        let row=arrange(ProposedViewSize(width:bounds.width,height:nil),subviews).1
        for (i,s) in subviews.enumerated() {
            let r=row[i];s.place(at:CGPoint(x:bounds.minX+r.minX,y:bounds.minY+r.minY),anchor:.topLeading,proposal:ProposedViewSize(r.size))
        }
    }
}
enum GlassMotion {
    struct Step {let active:Int;let next:Int?;let blend:Double}
    static func step(_ words:[Piece],time:Double)->Step? {
        guard let i=words.lastIndex(where:{$0.at<=time}) else{return nil}
        guard words.indices.contains(i+1) else{return Step(active:i,next:nil,blend:0)}
        let delta=words[i+1].at-words[i].at
        let travel=min(0.25,max(0.05,delta*0.49))
        let raw=max(0,min(1,(time-(words[i+1].at-travel))/travel))
        return Step(active:i,next:i+1,blend:raw*raw*(3-2*raw))
    }
    static func lerp(_ a:CGRect,_ b:CGRect,_ t:Double)->CGRect {
        CGRect(x:a.minX+(b.minX-a.minX)*t,y:a.minY+(b.minY-a.minY)*t,width:a.width+(b.width-a.width)*t,height:a.height+(b.height-a.height)*t)
    }
}

enum VocalFill {
    static func fill(from start:Double,to end:Double,at t:Double)->Double {
        let v=max(0,min(1,(t-start)/max(0.055,end-start)))
        return v*v*(3-2*v)
    }
}
enum Palette {
    static let base = Color(red:0.065,green:0.066,blue:0.074)
    static let accent = Color(red:0.77,green:0.79,blue:0.94)
    static let secondary = Color.white.opacity(0.61)
    static let sung = Color(white:0.98)
    static let ready = Color(red:0.63,green:0.65,blue:0.74)
}

// The graphic is local, static and independent of artwork providers.
struct CoverTile:View {
    let key:CoverKey?
    @MainActor final class TileState:ObservableObject {
        @Published var artwork:(CoverKey,CGImage)?
    }
    @StateObject private var tile=TileState()
    var body:some View {
        Group {
            if let (loaded,artwork)=tile.artwork,loaded==key {
                Image(decorative:artwork,scale:2).resizable().scaledToFill()
            } else {
                WaveMark()
            }
        }
        .frame(width:44,height:44)
        .clipShape(RoundedRectangle(cornerRadius:9,style:.continuous))
        .accessibilityHidden(true)
        .task(id:key,priority:.utility) {
            guard let key else{tile.artwork=nil;return}
            if tile.artwork?.0==key {return}
            tile.artwork=nil
            do {try await Task.sleep(for:.milliseconds(180))} catch {return}
            guard let image=await Covers.shared.image(key),!Task.isCancelled else{return}
            tile.artwork=(key,image)
        }
    }
}

struct WaveMark: View {
    var body: some View {
        Canvas { context,size in
            for n in 0..<13 {
                let t=Double(n)/12
                var path=Path()
                path.move(to:.init(x:-2,y:14+t*27))
                path.addCurve(to:.init(x:47,y:1+t*22),
                              control1:.init(x:20-t*8,y:47-t*19),
                              control2:.init(x:22+t*6,y:-16+t*41))
                context.stroke(path,with:.color(Palette.accent.opacity(0.97-0.44*t)),lineWidth:1.25)
            }
        }
        .frame(width:44,height:44)
        .background(Color(red:0.20,green:0.21,blue:0.29))
        .clipShape(RoundedRectangle(cornerRadius:9,style:.continuous))
        .accessibilityHidden(true)
    }
}

// Use the existing playback samples. Only the small dot group interpolates.
struct IntroDots: View, Animatable {
    var time:Double
    var animatableData:Double {
        get {time}
        set {time=newValue}
    }
    static func lift(_ time:Double,_ index:Int)->Double {
        let angle=(time-Double(index)*0.17)*2*Double.pi/1.36
        let peak=max(0,cos(angle))
        return peak*peak
    }
    var body: some View {
        HStack(spacing:8) {
            ForEach(0..<3) { i in
                let h=Self.lift(time,i)
                Circle().fill(Palette.accent.mix(with:.white,by:h))
                    .frame(width:10,height:10)
                    .opacity(0.48+0.52*h)
                    .offset(y:4-13*h)
            }
        }.frame(height:46)
    }
}

// Keep the glyphs fixed. Advance a feathered leading edge across the current
// word and carry a soft tint into the start of the next word.
struct VocalSweep: View, Animatable {
    let text:String
    var progress:Double
    var attack=false
    var animatableData:Double {
        get {progress}
        set {progress=newValue}
    }
    var body: some View {
        let q=max(0,min(1,progress))
        let crest=Palette.accent.mix(with:Palette.sung,by:attack ? 1 : q)
        let edge=Palette.ready.mix(with:crest,by:min(1,max(0,1+progress*4)))
        Text(text).foregroundStyle(LinearGradient(stops:[
            .init(color:Palette.sung,location:max(0,q-0.23)),
            .init(color:edge,location:q),
            .init(color:Palette.ready,location:min(1,q+0.26+(attack ? 0.54*max(0,1-q*2) : 0)))
        ],startPoint:.leading,endPoint:.trailing))
    }
}
enum SweepTiming {
    static func fill(_ t:Double,from start:Double,to end:Double)->Double {
        max(0,min(1,(t-start)/max(0.05,end-start)))
    }
    static func moving(_ t:Double,from start:Double,to end:Double)->Bool {
        t>=start-0.21 && t<=end+0.21
    }
}
struct VocalLine: View {
    let words:[Piece]
    let lineEnd:Double
    let time:Double
    let isActive:Bool
    let wasSung:Bool
    let smooth:Bool
    let centered:Bool
    var tapped=false
    var body: some View {
        WordFlow(joins:words.map(\.joined),centered:centered,gap:centered ? 9 : 6,lineGap:3) {
            ForEach(Array(words.enumerated()),id:\.offset) { i,w in
                let visible=w.text.trimmingCharacters(in:.whitespacesAndNewlines)
                let end=w.until ?? (i+1<words.count ? words[i+1].at : min(w.at+1.6,max(w.at+0.12,lineEnd-0.045)))
                if isActive && SweepTiming.moving(time,from:w.at,to:end) {
                    let fraction=time<w.at ? max(-0.25,(time-w.at)/0.56) : SweepTiming.fill(time,from:w.at,to:end)
                    VocalSweep(text:visible,progress:fraction,attack:tapped && i==0)
                        .animation(smooth ? .linear(duration:tapped ? 0.10 : 0.18) : nil,value:fraction)
                } else {
                    Text(visible).foregroundStyle(isActive ? (time>=end ? Palette.sung : Palette.ready) : Color.white.opacity(wasSung ? 0.40 : 0.49))
                }
            }
        }
        .accessibilityElement(children:.combine)
    }
}

// Read ONLY the first field of the 2.4.1 Go store. Stop on any schema
// mismatch. A saved preference is not proof of substitution of a song.
enum OriginalVersions {
    static let legacy=URL(fileURLWithPath:"/Applications/F_ckCensor для Караоке.app")
    static func embedded(in bundle:URL)->URL {
        bundle.appendingPathComponent("Contents/Helpers/Караоке Помощник.app",isDirectory:true)
    }
    static var helper:URL? {
        let local=embedded(in:Bundle.main.bundleURL)
        return [local,legacy].first { Bundle(url:$0)?.bundleIdentifier == identifier }
    }
    static let configuredKey="karaoke-embedded-helper-opt-in"
    static let identifier="local.ivan.fkcensor.karaokebridge"
    static let prefix=Array("{\n  \"settings\": {\n    \"enabled\": ".utf8)
    static func preference(_ file:URL)->Bool? {
        let fd=Darwin.open(file.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return nil}
        defer {_=Darwin.close(fd)}
        var info=stat()
        guard fstat(fd,&info)==0,(info.st_mode&S_IFMT)==S_IFREG,info.st_uid==getuid() else{return nil}
        func byte()->UInt8? {
            var b:UInt8=0
            return Darwin.read(fd,&b,1)==1 ? b : nil
        }
        for expected in prefix where byte() != expected {return nil}
        guard let first=byte(),first==116 || first==102 else{return nil}
        let remainder=first==116 ? "rue," : "alse,"
        for expected in remainder.utf8 where byte() != expected {return nil}
        return first==116
    }
    static func saved()->Bool? {
        let file=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/F_ckCensor/state.json")
        return preference(file)
    }
    @MainActor static var runningApp:NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier:identifier)
            .first { candidate in
                guard !candidate.isTerminated else{return false}
                let path=candidate.bundleURL?.standardizedFileURL.path
                return path == helper?.standardizedFileURL.path || path == legacy.standardizedFileURL.path
            }
    }
    @MainActor static var running:Bool {runningApp != nil}
    @MainActor static func startHiddenIfConfigured() {
        guard !running,
              NSRunningApplication.runningApplications(withBundleIdentifier:"ru.s4yn3x.fckcensor").isEmpty,
              (UserDefaults.standard.bool(forKey:configuredKey) || helper==legacy),
              let url=helper else{return}
        let config=NSWorkspace.OpenConfiguration()
        config.activates=false;config.arguments=["--tray"]
        NSWorkspace.shared.openApplication(at:url,configuration:config,completionHandler:nil)
    }
    @MainActor static func show() {
        guard let url=runningApp?.bundleURL ?? helper else{return}
        UserDefaults.standard.set(true,forKey:configuredKey)
        let config=NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance=false;config.activates=true
        NSWorkspace.shared.openApplication(at:url,configuration:config,completionHandler:nil)
    }
    static func label(_ enabled:Bool?)->String {
        switch enabled {
        case true: return "В настройках включены"
        case false: return "В настройках выключены"
        default:return "Статус настроек недоступен"
        }
    }
}

@MainActor final class OriginalMenuState:ObservableObject {
    @Published var open=false
    @Published var saved:Bool?
    @Published var running=false
    @Published var connected=false
    func refresh(_ fresh:Bool) {
        running=OriginalVersions.running
        saved=OriginalVersions.saved()
        connected=running && fresh
    }
}

// One stable hit surface for the whole line, independent of how many
// word and backing-vocal views SwiftUI replaces during a press.
struct LineClickSurface:NSViewRepresentable {
    let identity:Identity
    let seek:()->Void
    struct Identity:Equatable {
        let track:String
        let index:Int
        let start:Double
    }
    final class Surface:NSView {
        var identity:Identity?
        var seek:(()->Void)?
        private var down:(key:Identity,point:NSPoint)?
        override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
        override func resetCursorRects() {addCursorRect(bounds,cursor:.pointingHand)}
        override func mouseDown(with event:NSEvent) {
            down=nil
            guard let identity else{return}
            let point=convert(event.locationInWindow,from:nil)
            guard bounds.contains(point) else{return}
            down=(identity,event.locationInWindow)
        }
        override func mouseDragged(with event:NSEvent) {
            if let d=down,hypot(event.locationInWindow.x-d.point.x,event.locationInWindow.y-d.point.y)>7 {down=nil}
        }
        override func mouseUp(with event:NSEvent) {
            let press=down;down=nil
            guard let press,press.key==identity,
                  hypot(event.locationInWindow.x-press.point.x,event.locationInWindow.y-press.point.y)<=7,
                  bounds.contains(convert(event.locationInWindow,from:nil)) else{return}
            seek?()
        }
        override func viewWillMove(toWindow newWindow:NSWindow?) {
            if newWindow==nil {down=nil}
            super.viewWillMove(toWindow:newWindow)
        }
    }
    func makeNSView(context:Context)->Surface {
        let view=Surface()
        view.setAccessibilityElement(false)
        return view
    }
    func updateNSView(_ view:Surface,context:Context) {
        view.identity=identity;view.seek=seek
    }
}

private struct PlayerSwitcher: View {
    let spotify:Bool
    let choose:(Bool)->Void
    var body:some View {
        HStack(spacing:4) {
            item("Яндекс Музыка",false)
            item("Spotify",true)
        }
        .padding(3)
        .background(Color.white.opacity(0.055),in:Capsule())
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Плеер")
    }
    private func item(_ label:String,_ isSpotify:Bool)->some View {
        let selected=spotify==isSpotify
        return Button {choose(isSpotify)} label: {
            Text(label).font(.system(size:12,weight:selected ? .semibold : .medium))
                .foregroundStyle(Color.white.opacity(selected ? 0.96 : 0.68))
                .lineLimit(1).fixedSize()
                .padding(.horizontal,13).frame(height:29)
                .background(selected ? Color.white.opacity(0.13) : Color.clear,in:Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct Panel: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @StateObject private var originals=OriginalMenuState()
    @StateObject private var hover=RailHover()
    @MainActor private final class RailHover:ObservableObject {
        @Published var active=false
    }
    @StateObject private var p:Player
    private let preview:Bool
    init(scene:String?=nil) {
        preview=scene != nil
        if let scene {
            let v=Player()
            let track="Огни на воде · Северная линия"
            v.track=track
            if scene=="spotify-menu" {v.configurePreviewPlayer(true)}
            v.limit=214
            v.actualPlaying=scene != "pause"
            v.syncStatus=v.actualPlaying ? "Синхро с Яндекс Музыкой" : "Яндекс Музыка на паузе"
            if scene=="empty" {
                v.syncStatus="Тайминги не найдены"
                v.position=71
            } else {
                v.activate((scene=="blank" ? "[00:00.01]\n" : "") + """
                [00:12.00]Город гасит фонари
                [00:16.00]Ночь качает провода
                [00:20.00]В отражении витрин
                [00:24.00]<00:24.00>Мы <00:24.41>плывём <00:25.48>по <00:25.77>огням
                [00:28.00]И над нами тишина
                [00:31.00]Только ветер за спиной
                [00:35.00]Слышишь, как река
                [00:39.00]Говорит со мной
                """,name:track,duration:214)
                let target:Double = switch scene {
                case "intro": 4.25
                case "first": 4.08
                case "last": 4.42
                case "blank": 4.25
                case "count": 10.5
                case "pause": 29.36
                default: 25.02
                }
                v.position=target-v.shift
            }
            _p=StateObject(wrappedValue:v)
        } else {
            _p=StateObject(wrappedValue:Player())
        }
    }
    var wide:Bool {p.wideWindow}
    var current:Int? {LRC.active(p.lines,p.lyricsPosition+p.shift)}
    struct FollowRow:Equatable {
        let index:Int?
        let epoch:Int
        func shouldAnimate(after old:FollowRow)->Bool {
            guard epoch==old.epoch,let a=old.index,let b=index else{return false}
            return a != b && abs(a-b)<=3
        }
    }
    var followRow:FollowRow {FollowRow(index:intro == nil ? current : nil,epoch:p.followEpoch)}
    static func visibleLines(_ lines:[Lyric])->ArraySlice<Lyric> {
        lines.drop(while:{$0.text.isEmpty})
    }
    var smooth:Bool {!reduced && p.displayedPlaying && p.requestedPosition==nil && !preview}
    var intro:Int? {guard let first=p.lines.first(where:{!$0.text.isEmpty}) else{return nil};return Intro.mode(now:p.lyricsPosition+p.shift,first:first.at)}
    func stamp(_ t:Double) -> String {let v=max(0,Int(t));return String(format:"%d:%02d",v/60,v%60)}
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                CoverTile(key:preview ? nil : p.coverKey)
                VStack(alignment:.leading,spacing:3) {
                    Text(p.track.isEmpty ? "Караоке" : (p.track.components(separatedBy:" · ").first ?? p.track))
                        .font(.system(size:17,weight:.bold)).tracking(-0.25).lineLimit(1)
                    if let divider=p.track.range(of:" · ") {
                        Text(String(p.track[divider.upperBound...]))
                            .font(.system(size:14,weight:.medium)).foregroundStyle(Palette.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength:0)
                if preview { moreIcon } else {
                    Button {
                        originals.refresh(p.hasFreshPlayback)
                        originals.open.toggle()
                    } label:{moreIcon.contentShape(Rectangle())}
                    .buttonStyle(.plain)
                    .help("Параметры")
                    .accessibilityLabel("Параметры")
                    .popover(isPresented:$originals.open,arrowEdge:.bottom) {optionsPanel}
                }
                Button {
                    p.floating.toggle(); (NSApp.keyWindow ?? NSApp.mainWindow)?.level=p.floating ? .floating : .normal
                } label:{Image(systemName:p.floating ? "pin.fill" : "pin").font(.system(size:14,weight:.medium)).frame(width:27,height:27)}.buttonStyle(.plain).foregroundStyle(.white.opacity(p.floating ? 0.9 : 0.64)).help(p.floating ? "Открепить окно" : "Поверх окон")
            }.padding(.horizontal,23).padding(.top,16).padding(.bottom,8)
            PlayerSwitcher(spotify:p.spotify) { target in
                originals.open=false
                p.selectSpotify(target)
            }
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,23).padding(.bottom,11)
            if !p.candidates.isEmpty {
                Text(p.note).font(.callout).foregroundStyle(Palette.secondary)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,23)
            }
            if !p.candidates.isEmpty {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(p.candidates) { h in
                            Button {
                                p.choose(h)
                            } label: {
                                HStack{
                                    VStack(alignment:.leading,spacing:3){
                                        Text(h.trackName).font(.headline)
                                        Text([h.artistName,h.albumName ?? ""].filter{!$0.isEmpty}.joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let d=h.duration {Text(stamp(d)).font(.caption.monospacedDigit()).foregroundStyle(Palette.accent)}
                                }.padding(9).frame(maxWidth:.infinity,alignment:.leading).background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:10))
                            }.buttonStyle(.plain)
                        }
                    }.padding(18)
                }.frame(maxHeight:.infinity)
            } else if !p.plainText.isEmpty {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        Text(p.plainLabel.isEmpty ? "БЕЗ ТАЙМИНГОВ" : p.plainLabel.uppercased()+" · БЕЗ ТАЙМИНГОВ")
                            .font(.system(size:10,weight:.semibold)).tracking(2.0).foregroundStyle(.white.opacity(0.52))
                            .padding(.bottom,9)
                        Text(p.plainText).font(.system(size:wide ? 28 : 20,weight:.medium)).lineSpacing(7)
                            .multilineTextAlignment(wide ? .center : .leading)
                            .foregroundStyle(.white.opacity(0.84)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:wide ? .center : .leading)
                    }.frame(maxWidth:wide ? 700 : .infinity).padding(.horizontal,27).padding(.vertical,26).frame(maxWidth:.infinity)
                }.frame(maxHeight:.infinity)
            } else if p.lines.isEmpty {
                emptyState
            } else {
                lyrics
            }
            controls
            if !p.actionNote.isEmpty && p.actionNote != "Перематываю…" {
                Text(p.actionNote).font(.caption).foregroundStyle(Palette.secondary)
                    .padding(.horizontal,24).padding(.bottom,10)
            }
        }.background(Palette.base)
        .foregroundStyle(.white).preferredColorScheme(.dark).tint(Palette.accent).frame(minWidth:415,minHeight:510)
        .onGeometryChange(for:Bool.self,of:{$0.size.width>=760}) {if p.wideWindow != $0 {p.wideWindow=$0}}
        .onAppear {if !preview {p.enableFollow(true)}}
        .onDisappear {if !preview {p.suspendRendering()}}
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didMiniaturizeNotification)) { event in
            if !preview,(event.object as? NSWindow)?.title=="Караоке" {p.suspendRendering()}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didDeminiaturizeNotification)) { event in
            if !preview,(event.object as? NSWindow)?.title=="Караоке" {p.wakeRendering()}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didHideNotification)) { _ in
            if !preview {p.suspendRendering()}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didUnhideNotification)) { _ in
            if !preview {p.wakeRendering()}
        }
        .sheet(isPresented:$p.showPaste) {
            VStack(alignment:.leading,spacing:13){
                Text("Вставить слова песни").font(.title2.bold())
                Text("Текст будет виден до смены трека, без подсветки по времени.").font(.callout).foregroundStyle(.secondary)
                TextEditor(text:$p.draft).font(.system(size:15)).frame(minHeight:185)
                HStack{Button("Отмена"){p.showPaste=false};Spacer();Button("Показать текст"){p.pasteLyrics()}.keyboardShortcut(.defaultAction).disabled(p.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)}
            }.padding(20).frame(minWidth:380)
        }
        .fileImporter(isPresented:$p.importing,allowedContentTypes:[UTType(filenameExtension:"lrc") ?? .plainText,.plainText]) { result in
            switch result {case .success(let url): let allowed=url.startAccessingSecurityScopedResource(); defer{if allowed{url.stopAccessingSecurityScopedResource()}}; p.loadFile(url); if !p.lines.isEmpty {p.edit=false}
            case .failure: p.note="Не удалось открыть файл."}
        }
    }
    private var optionsPanel:some View {
        VStack(alignment:.leading,spacing:9) {
            Text("Текст").font(.caption.weight(.semibold)).foregroundStyle(Palette.secondary)
            option("Забрать текст из браузера","doc.on.clipboard") {p.importFromGeniusBrowser()}
                .keyboardShortcut("v",modifiers:[.command,.shift])
            option("Вставить слова песни…","text.quote") {p.showPaste=true}
            option("Импортировать .lrc","doc") {p.importing=true}
            option("Открыть текст на Genius","arrow.up.right.square") {
                NSWorkspace.shared.open(URLs.genius(p.title,p.artist))
            }.disabled(p.title.isEmpty)
            Divider()
            HStack(spacing:11) {
                Text("Сдвиг текста").font(.system(size:12))
                Spacer()
                Button {p.shift=max(-15,p.shift-0.10)} label:{Image(systemName:"minus").frame(width:22,height:20)}
                    .accessibilityLabel("На 0,10 секунды позже")
                Button {p.shift = -0.22} label:{Image(systemName:"arrow.counterclockwise").frame(width:22,height:20)}
                    .accessibilityLabel("Сбросить задержку")
                Button {p.shift=min(15,p.shift+0.10)} label:{Image(systemName:"plus").frame(width:22,height:20)}
                    .accessibilityLabel("На 0,10 секунды раньше")
            }.buttonStyle(.borderless)
            Divider()
            Text("Оригинальные версии · Яндекс Музыка")
                .font(.caption.weight(.semibold)).foregroundStyle(Palette.secondary)
            Text(OriginalVersions.label(originals.saved)).font(.caption).foregroundStyle(Palette.secondary)
            option(originals.running ? "Настройки помощника…" : "Подключить Яндекс Музыку…","waveform") {
                OriginalVersions.show()
            }.disabled(OriginalVersions.helper == nil)
        }.padding(14).frame(width:278).background(Palette.base)
    }
    private func option(_ title:String,_ icon:String,action:@escaping ()->Void)->some View {
        Button {
            originals.open=false
            DispatchQueue.main.async {action()}
        } label: {
            Label(title,systemImage:icon)
                .font(.system(size:12,weight:.medium))
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(.vertical,4)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    var moreIcon:some View {
        Image(systemName:"ellipsis").font(.system(size:16,weight:.bold))
            .foregroundStyle(.white.opacity(0.75)).frame(width:28,height:28)
    }
    private var controls:some View {
        VStack(spacing:0) {
            GeometryReader { geo in
                let pct=min(1,max(0,p.displayedPosition/max(1,p.limit)))
                let dragging=p.scrubPreview != nil
                let engaged=(hover.active || dragging) && p.canScrub
                let thickness:CGFloat=engaged ? 6 : 4
                ZStack(alignment:.leading) {
                    Capsule().fill(.white.opacity(0.17)).frame(height:thickness)
                    Capsule().fill(Color(white:0.90)).frame(width:geo.size.width*pct,height:thickness)
                    if engaged {
                        Circle().fill(.white).frame(width:11,height:11)
                            .offset(x:max(0,min(max(0,geo.size.width-11),geo.size.width*pct-5.5)))
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
                 .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0)
                        .onChanged {v in
                            if p.canScrub {p.scrubPreview=SeekBar.seconds(v.location.x,width:geo.size.width,duration:p.limit)}
                        }
                        .onEnded {v in
                            guard p.canScrub,let seconds=SeekBar.seconds(v.location.x,width:geo.size.width,duration:p.limit) else{p.scrubPreview=nil;return}
                            p.scrubTo(seconds)
                        })
                }.frame(height:28)
                 .onHover { inside in hover.active=inside }
                 .help("Нажми или перетащи, чтобы перемотать")
                 .accessibilityLabel("Позиция трека")
                 .accessibilityValue(stamp(p.displayedPosition))
                 .accessibilityAdjustableAction {d in
                    if p.canScrub {
                        switch d {
                        case .increment:p.scrubTo(p.displayedPosition+5)
                        case .decrement:p.scrubTo(p.displayedPosition-5)
                        @unknown default:break
                        }
                    }
                 }
            ZStack {
                HStack {
                    Text(stamp(p.displayedPosition))
                    Spacer()
                    Text(p.track.isEmpty ? "–:––" : stamp(p.limit))
                }
                .font(.system(size:13,weight:.medium).monospacedDigit())
                .foregroundStyle(p.scrubPreview == nil ? Palette.secondary : Color.white)
                .allowsHitTesting(false)
                Button {p.userToggle()} label:{
                    Image(systemName:p.displayedPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size:24,weight:.semibold))
                        .foregroundStyle(Color(white:0.96))
                        .offset(x:p.displayedPlaying ? 0 : 1)
                        .frame(width:52,height:42).contentShape(Rectangle())
                }.buttonStyle(.plain)
                 .accessibilityLabel(p.displayedPlaying ? "Пауза" : "Воспроизвести")
                 .accessibilityValue(p.syncStatus)
                 .help(p.displayedPlaying ? "Пауза" : "Воспроизвести")
                 .disabled(p.lines.isEmpty && !p.automatic)
            }
        }.frame(maxWidth:wide ? 620 : .infinity)
         .padding(.horizontal,25).padding(.top,3).padding(.bottom,12)
         .frame(maxWidth:.infinity)
    }
    var emptyState:some View {
        VStack(spacing:12) {
            let waiting=p.track.isEmpty
            Image(systemName:waiting ? "music.note" : "text.quote")
                .font(.system(size:31,weight:.medium)).foregroundStyle(Palette.accent)
                .padding(.bottom,5)
            Text(waiting ? "Включи музыку" : (p.loading ? "Ищем текст…" : "Текст не найден"))
                .font(.system(size:25,weight:.bold)).tracking(-0.45)
            if !p.loading {
                if waiting { Text(p.spotify ? "Включи трек в Spotify" : "Выбери трек в Яндекс Музыке")
                    .multilineTextAlignment(.center).font(.system(size:14)).lineSpacing(2)
                    .foregroundStyle(Palette.secondary).frame(maxWidth:270) }
                if !waiting {
                    Text(p.syncStatus).font(.system(size:13)).foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center).lineLimit(2)
                    HStack(spacing:10) {
                        Button { p.showPaste=true } label: {
                            Text("Вставить слова").foregroundStyle(Palette.base)
                                .padding(.horizontal,16).frame(height:34).background(.white.opacity(0.92),in:Capsule())
                        }
                        Button {p.importing=true} label:{
                            Text("Открыть .lrc").padding(.horizontal,16).frame(height:34)
                                .background(.white.opacity(0.09),in:Capsule())
                        }
                    }.font(.system(size:13,weight:.semibold)).buttonStyle(.plain).padding(.top,8)
                    Button("Забрать из браузера") {p.importFromGeniusBrowser()}
                        .font(.system(size:13,weight:.medium)).buttonStyle(.plain).foregroundStyle(Palette.accent)
                }
            }
        }.padding(20).frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    @ViewBuilder func leadIn(_ height:CGFloat)->some View {
        // This space belongs to the scroll content. It stays the same size
        // when singing starts, so the first lyric never moves under the dots.
        VStack(alignment:wide ? .center : .leading,spacing:0) {
            Spacer(minLength:0)
            if let phase=intro {
                if phase==0 {
                    IntroDots(time:reduced ? 0.9 : p.lyricsPosition+p.shift)
                        .animation(smooth ? .linear(duration:0.19) : nil,value:p.lyricsPosition)
                        .accessibilityLabel("До вступления больше трёх секунд")
                } else {
                    Text(String(phase)).font(.system(size:40,weight:.bold)).monospacedDigit()
                        .foregroundStyle(Palette.accent)
                        .contentTransition(.numericText(countsDown:true))
                        .animation(smooth ? .easeOut(duration:0.16) : nil,value:phase)
                        .frame(height:46)
                }
            }
        }.frame(maxWidth:.infinity,alignment:wide ? .center : .leading)
         .frame(height:max(56,height/2-(wide ? 60 : 46)),alignment:.bottom)
         .id(-1)
    }
    func row(_ lyric:Lyric)->some View {
        let active=current==lyric.id
        let sung=(current ?? -1)>lyric.id
        let time=lyric.at
        let key=LineClickSurface.Identity(track:p.track,index:lyric.id,start:time)
        return VStack(alignment:wide ? .center : .leading,spacing:4) {
            lineView(lyric,active:active,sung:sung)
        }
                .font(.system(size:wide ? 44 : 30,weight:.bold))
                .tracking(wide ? -1.0 : -0.65)
                .multilineTextAlignment(wide ? .center : .leading)
                .frame(maxWidth:.infinity,alignment:wide ? .center : .leading)
                .padding(.vertical,5)
                .contentShape(Rectangle())
        .overlay {
            if !preview {
                LineClickSurface(identity:key) {p.userSeek(time)}
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .id(lyric.id)
        .accessibilityElement(children:.ignore).accessibilityLabel(lyric.text)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {p.userSeek(time)}
         .accessibilityHint("Перемотать к этой строке")
         .help("Перемотать к \(stamp(lyric.at))")
    }
    var lyrics:some View {
        GeometryReader { geo in
            let height=geo.size.height
            let gap:CGFloat=wide ? 24 : 17
            Group {
                if preview {
                    // ImageRenderer cannot render an AppKit scroll view.
                    // Share the actual row, lead-in and spacing with the app.
                    let start=max(0,(current ?? 0)-3)
                    VStack(alignment:.leading,spacing:gap) {
                        if intro != nil {leadIn(height)}
                        ForEach(Self.visibleLines(p.lines).dropFirst(start)) { lyric in row(lyric) }
                    }.fixedSize(horizontal:false,vertical:true)
                     .padding(.horizontal,25)
                     .frame(width:geo.size.width,height:height,alignment:.top)
                     .offset(y:intro != nil ? 0 : height/2-3*(46+gap)-23)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:gap) {
                                leadIn(height)
                                ForEach(Self.visibleLines(p.lines)) { lyric in row(lyric) }
                                if let c=p.unisonCredit {
                                    VStack(alignment:wide ? .center : .leading,spacing:4) {
                                        Link("Lyrics from Unison",destination:c.track)
                                        Link(destination:c.author) {Text(verbatim:c.name)}
                                    }.font(.system(size:13,weight:.medium))
                                     .foregroundStyle(Palette.accent).padding(.top,10)
                                     .frame(maxWidth:.infinity,alignment:wide ? .center : .leading)
                                }
                            }.frame(maxWidth:wide ? 830 : .infinity)
                             .padding(.horizontal,25).padding(.bottom,height/2)
                             .frame(maxWidth:.infinity)
                        }
                        .scrollIndicators(.hidden)
                        .onChange(of:followRow,initial:true) { before,new in
                            if !reduced && new.shouldAnimate(after:before), let idx=new.index {
                                withAnimation(.timingCurve(0.22,0.68,0.25,1,duration:0.24)) {
                                    proxy.scrollTo(idx,anchor:.center)
                                }
                            } else {
                                var tx=Transaction(animation:nil)
                                tx.disablesAnimations=true
                                withTransaction(tx) {
                                    proxy.scrollTo(new.index ?? -1,anchor:new.index==nil ? .top : .center)
                                }
                            }
                        }
                    }
                }
            }.clipped()
             .overlay(alignment:.top) { edgeFade(.top,.bottom) }
             .overlay(alignment:.bottom) { edgeFade(.bottom,.top) }
        }
    }
    func edgeFade(_ start:UnitPoint,_ end:UnitPoint)->some View {
        LinearGradient(colors:[Palette.base,Palette.base.opacity(0)],startPoint:start,endPoint:end)
            .frame(height:42).allowsHitTesting(false)
    }
    @ViewBuilder func lineView(_ lyric:Lyric,active:Bool,sung:Bool)->some View {
        let parts=lyric.pieces.isEmpty ? (p.estimated[lyric.id] ?? []) : lyric.pieces
        let end=lyric.id+1 < p.lines.count ? p.lines[lyric.id+1].at : lyric.at+2
        if !parts.isEmpty {
            let now=p.highlightTime(for:lyric,until:end)
            let tapped=active && p.seekCue?.line==lyric.at
            let animate=smooth || (tapped && !reduced && p.displayedPlaying && !preview)
            let overlap=sung && now<(parts.last?.until ?? 0)
            if active || overlap {
                VocalLine(words:parts,lineEnd:end,time:now,isActive:true,wasSung:false,smooth:animate,centered:wide,tapped:tapped)

            } else {
                VocalLine(words:parts,lineEnd:end,time:0,isActive:false,wasSung:sung,smooth:false,centered:wide)
            }
            if !lyric.backing.isEmpty {
                let lit=active || (sung && now<(lyric.backing.last?.until ?? 0))
                VocalLine(words:lyric.backing,lineEnd:end,time:lit ? now : 0,isActive:lit,wasSung:sung,smooth:lit && animate,centered:wide)

                    .font(.system(size:wide ? 27 : 19,weight:.semibold)).opacity(0.82)
            }
        } else {
            Text(lyric.text.isEmpty ? "·" : lyric.text).foregroundStyle(.white.opacity(active ? 0.86 : (sung ? 0.48 : 0.30)))
        }
    }
}

@main struct KaraokeApp: App {
    init() {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--test-provider-fixture" {
            guard let data=try? Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2])), let hits=try? JSONDecoder().decode([Hit].self,from:data), hits.contains(where:{!LRC.parse($0.syncedLyrics ?? "").isEmpty}) else { exit(3) }
            print("PASS: live LRCLIB response decodes and contains timed lines"); exit(0)
        }
        if CommandLine.arguments.dropFirst().first=="--test-spotify" {
            let id="spotify:track:0123456789ABCDEFGHIJKL"
            func raw(_ duration:String,_ pos:String,_ playing:String,_ uri:String)->String {
                [uri,"Песня","Дуэт","Альбом",duration,pos,playing].joined(separator:"\u{1F}")
            }
            guard let a=SpotifyBridge.snapshot(raw("150123","12500","true",id),now:100),
                  let b=SpotifyBridge.snapshot(raw("150","12500","false",id),now:100),
                  a.durationMs==150123,b.durationMs==150000,a.playing,!b.playing,
                  a.time(at:100.25)==12.75,b.time(at:100.25)==12.5,
                  SpotifyBridge.snapshot(raw("150","-1","false",id),now:100)==nil,
                  SpotifyBridge.snapshot(raw("150","100","false","spotify:ad:0123456789ABCDEFGHIJKL"),now:100)==nil else{exit(69)}
            print("PASS: track-only Spotify metadata, seconds/ms, live clock, paused clock and invalid inputs")
            exit(0)
        }
        if CommandLine.arguments.dropFirst().first=="--test-packaged-helper" {
            let path=OriginalVersions.embedded(in:Bundle.main.bundleURL)
            guard OriginalVersions.helper == path,
                  let bundle=Bundle(url:path),bundle.bundleIdentifier==OriginalVersions.identifier,
                  let executable=bundle.executablePath,FileManager.default.isExecutableFile(atPath:executable),
                  Bundle.main.url(forResource:"F_ckCensor-LICENSE",withExtension:"txt") != nil else {exit(68)}
            print("PASS: bundle-relative helper, executable, identifier and license")
            exit(0)
        }
        if CommandLine.arguments.dropFirst().first=="--test-originals" {
            let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                let f=dir.appendingPathComponent("mock.json")
                let link=dir.appendingPathComponent("link")
                for flag in [true,false] {
                    let bytes=Data(OriginalVersions.prefix)+Data((flag ? "true," : "false,").utf8)
                    try bytes.write(to:f)
                    guard OriginalVersions.preference(f)==flag else{exit(50)}
                }
                try FileManager.default.createSymbolicLink(at:link,withDestinationURL:f)
                guard OriginalVersions.preference(link)==nil else{exit(51)}
                try Data("{}".utf8).write(to:f)
                guard OriginalVersions.preference(f)==nil else{exit(52)}
                try FileManager.default.removeItem(at:dir)
                print("PASS: synthetic enabled/disabled, unknown schema and symlink protection");exit(0)
            } catch {exit(53)}
        }
        if CommandLine.arguments.dropFirst().first=="--test-seek-cue" {
            let cue=SeekCue(line:12,issued:100)
            func check(_ actual:Double,_ want:Double,_ id:Int = #line) {
                guard abs(actual-want)<0.00001 else{print("FAIL seek cue",id);exit(44)}
            }
            func sample(_ dt:Double,_ playing:Bool=true,_ next:Double=18)->Double {
                cue.sample(actual:50,pending:12.255,shift:-0.22,playing:playing,paint:100+dt,next:next)
            }
            check(sample(-0.2),12.035)
            check(sample(0),12.035)
            check(sample(0.14),12.175)
            check(sample(0.28),12.315)
            check(sample(0.45,false),12.035)
            check(sample(0.4,true,12.25),12.249)
            check(sample(3),12.885)
            check(cue.sample(actual:13,pending:nil,shift:-0.22,playing:true,paint:100.35,next:18),12.78)
            check(cue.sample(actual:50,pending:nil,shift:-0.22,playing:true,paint:100.35,next:18),49.78)
            let p=Player()
            p.automatic=false;p.userSeek(32)
            check(p.lyricsPosition+p.shift,32.035)
            print("PASS: seek first sample, advancement before acknowledgement, pause, cap, next row, confirmation, rejection and manual offset")
            exit(0)
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[1]=="--test-genius-search" {
            let path=CommandLine.arguments[2]
            guard let data=try? Data(contentsOf:URL(fileURLWithPath:path)) else{exit(40)}
            func find(_ name:String,_ credits:String)->URL? {
                try? PlainGenius.select(data,title:name,artist:credits)
            }
            let song="ДИНАСТИЯ",duo="VILLIAN, madk1d"
            guard find(song,duo)?.absoluteString=="https://genius.com/Villian-and-madk1d-dynasty-lyrics",
                  find(song,"madk1d & VILLIAN") != nil,find(song,"VILLIAN")==nil,
                  find(song,"VILLIAN, Другой")==nil,find(song,"madk1d")==nil,
                  find(song+" (Live)",duo)==nil else{exit(41)}
            print("PASS: original duet selected, non-song hits skipped, incomplete or substituted credits rejected");exit(0)
        }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1]=="--test-genius-page" {
            guard let html=try? String(contentsOfFile:CommandLine.arguments[2],encoding:.utf8),
                  PlainGenius.sameTitle("Новая новогодняя","Новая новогодняя (New Year's Eve)"),
                  let lyrics=PlainGenius.parseHTML(html), lyrics.components(separatedBy:.newlines).count>12 else{exit(15)}
            print("PASS: verified Genius alternate title and parsed public page");exit(0)
        }
        if CommandLine.arguments.count == 4 && CommandLine.arguments[1]=="--test-verified-page" {
            guard let html=try? String(contentsOfFile:CommandLine.arguments[2],encoding:.utf8),
                 let lyrics=VerifiedPage.parse(html,title:CommandLine.arguments[3]),lyrics.components(separatedBy:.newlines).count>8 else{exit(14)}
            print("PASS: live public page and labelled plain-text fallback");exit(0)
        }
        if CommandLine.arguments.count==4 && CommandLine.arguments[1]=="--preview-cue" {
            let dt=Double(CommandLine.arguments[2]) ?? 0
            let cue=SeekCue(line:12,issued:100)
            let t=cue.sample(actual:80,pending:12.255,shift:-0.22,playing:true,paint:100+dt,next:15)
            let words=[Piece(at:12,text:"Ночь"),Piece(at:12.6,text:"качает"),Piece(at:13,text:"провода")]
            let line=VocalLine(words:words,lineEnd:15,time:t,isActive:true,wasSung:false,smooth:false,centered:false,tapped:true)
                .font(.system(size:30,weight:.bold)).tracking(-0.65).frame(width:380,height:60).padding(.leading,16).background(Palette.base)
            let r=ImageRenderer(content:line);r.scale=2
            guard let cg=r.cgImage,let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]) else{exit(45)}
            do {try png.write(to:URL(fileURLWithPath:CommandLine.arguments[3]))} catch {exit(46)}
            exit(0)
        }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1]=="--render-preview" {
            let scene=ProcessInfo.processInfo.environment["KARAOKE_SCENE"] ?? "playing"
            let frame=Panel(scene:scene).frame(width:456,height:615).environment(\.colorScheme,.dark)
            let renderer=ImageRenderer(content:frame)
            renderer.scale=2
            guard let cg=renderer.cgImage,
                let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]) else {exit(11)}
            do {try png.write(to:URL(fileURLWithPath:CommandLine.arguments[2]))} catch {exit(12)}
            print("Offscreen preview rendered");exit(0)
        }
        if CommandLine.arguments.dropFirst().first=="--test-unison" {
            UnisonTests.run(CommandLine.arguments.dropFirst(2).first);exit(0)
        }
        if CommandLine.arguments.contains("--test-cover") {
            let state=YandexState(title:"День + ночь",artist:"Артист",trackId:"999",album:"Берег",playing:false,positionKnown:true,durationMs:180000,positionMs:2400,atUnixMs:1)
            let json=#"{"result":{"tracks":{"results":[{"title":"День + ночь","artists":[{"name":"Артист"}],"albums":[{"title":"Другой"}],"durationMs":180000,"coverUri":"avatars.yandex.net/get-music-content/1/wrong/%%"},{"title":"День + ночь","artists":[{"name":"Артист"}],"albums":[{"title":"Берег"}],"durationMs":180100,"coverUri":"avatars.yandex.net/get-music-content/2/ok/%%"}]}}}"#
            guard let key=CoverKey(state),key.query?.absoluteString.contains("%2B")==true,
                  key.select(Data(json.utf8))?.absoluteString=="https://avatars.yandex.net/get-music-content/2/ok/100x100",
                  key.select(Data(json.replacingOccurrences(of:"180100",with:"199900").utf8))==nil,
                  key.select(Data(json.replacingOccurrences(of:"Артист",with:"Другой").utf8))==nil,
                  CoverKey.imageURL("avatars.yandex.net.evil.example/get-music-content/1/%%")==nil,
                  CoverKey.imageURL("avatars.yandex.net/get-music-content/../%%")==nil,
                  Covers.thumbnail(Data("bad".utf8))==nil else{exit(24)}
            print("PASS: artwork matching, host, invalid input and fallback");exit(0)
        }
        if CommandLine.arguments.contains("--test-design") {
            let lyrics=LRC.parse("[00:00.10]\n[00:12.00]Первая строка\n[00:14.00]\n[00:20.00]Вторая")
            guard Panel.visibleLines(lyrics).map(\.id)==[1,2,3] else {exit(20)}
            for i in 0..<3 {
                let t=4.08+Double(i)*0.17
                let h=(0..<3).map{IntroDots.lift(t,$0)}
                guard h[i]>0.999,h.filter({$0>0.99}).count==1 else {exit(21)}
                guard abs(IntroDots.lift(t+1.36,i)-h[i])<0.00001 else {exit(22)}
            }
            guard Intro.mode(now:8.999,first:12)==0, Intro.mode(now:9,first:12)==3,
                  Intro.mode(now:10,first:12)==2, Intro.mode(now:11,first:12)==1,
                  Intro.mode(now:12,first:12)==nil else {exit(23)}
            print("PASS: lead-in, LRC blank lines, dot sequence and countdown boundaries");exit(0)
        }
        if CommandLine.arguments.contains("--self-test") {
            func check(_ outcome:Bool) { if !outcome { fputs("FAIL\n",stderr); exit(2) } }
            let rows=LRC.parse("[ar:Test]\n[offset:-250]\n[00:02.50][00:04.25]<00:02.50>Раз <00:02.75>два\n[00:04.500]Готово\n")
            check(rows.count==3); check(rows[0].at==2.25); check(rows[1].at==4.00)
            check(rows[0].text=="Раз два"); check(rows[1].pieces.map(\.at)==[4.00,4.25])
            check(LRC.active(rows,2.24)==nil); check(LRC.active(rows,4.00)==1); check(LRC.active(rows,5)==2)
            check(LRC.parse("no tags").isEmpty); check(LRC.parse("[00:61.0]invalid").isEmpty)
            check(URLComponents(url:URLs.search("Rock & Рок","Тест / x"),resolvingAgainstBaseURL:false)?.queryItems?.first?.value=="Rock & Рок")
            let s=YandexState(title:"Трек",artist:"Тест",trackId:"12",album:"Альбом",playing:true,positionKnown:true,durationMs:120_000,positionMs:12400,atUnixMs:100000)
            check(s.time(at:101.25)==13.65); check(s.time(at:107)==nil)
            let json="[{\"id\":1,\"trackName\":\"Трек\",\"artistName\":\"Тест\",\"albumName\":\"Альбом\",\"duration\":120.5,\"syncedLyrics\":\"[00:02.00]Тест\"},{\"id\":2,\"trackName\":\"Трек\",\"artistName\":\"Не тот\",\"duration\":120.3},{\"id\":3,\"trackName\":\"Трек\",\"artistName\":\"Тест\",\"duration\":99}]"
            let pool=(try? JSONDecoder().decode([Hit].self,from:Data(json.utf8))) ?? []
            check(pool.count==3); check(pool.compactMap{Match.confidence($0,s)}.count==1)
            let paused=YandexState(title:"Трек",artist:"Тест",trackId:"12",album:nil,playing:false,positionKnown:true,durationMs:120_000,positionMs:3000,atUnixMs:100000)
            check(paused.time(at:102)==3)
            check(Panel.FollowRow(index:9,epoch:1).shouldAnimate(after:.init(index:8,epoch:1)))
            check(!Panel.FollowRow(index:9,epoch:2).shouldAnimate(after:.init(index:8,epoch:1)))
            check(!Panel.FollowRow(index:15,epoch:1).shouldAnimate(after:.init(index:8,epoch:1)))
            check(SeekBar.seconds(75,width:300,duration:180)==45)
            check(SeekBar.seconds(-30,width:300,duration:180)==0)
            check(SeekBar.seconds(350,width:300,duration:180)==180)
            check(SeekBar.seconds(30,width:0,duration:180)==nil)
            check(abs((LineSeek.position(17,shift:-0.22,track:paused,now:102) ?? -1)-17.255)<0.0001)
            check(LineSeek.position(.nan,shift:0,track:paused,now:102)==nil)
            check(LineSeek.position(121,shift:0,track:paused,now:102)==nil)
            check(LineSeek.position(17,shift:0,track:paused,now:106)==nil)
            let unloadedClock=YandexState(title:"Трек",artist:"Тест",trackId:"12",album:nil,playing:false,positionKnown:false,durationMs:120_000,positionMs:0,atUnixMs:100000)
            check(LineSeek.position(17,shift:0,track:unloadedClock,now:102) != nil)
            let words=WordTiming.guess("Раз два три",after:10,before:13)
            check(words.count==3); check(words[0].at==10); check(WordTiming.active(words,at:10.7)==1); check(WordTiming.active(words,at:9)==nil)
            check(ReadClock.presented(previous:1,target:1.04,elapsed:0.04,playing:false,freshSample:true)==1.04)
            var pc=PausePosition()
            check(pc.target(10.40,previous:10.20,playing:true,confirmedSeek:false)==10.40)
            check(pc.target(0.10,previous:10.40,playing:false,confirmedSeek:false)==10.40)
            check(pc.target(0.10,previous:10.40,playing:false,confirmedSeek:false)==10.40)
            check(pc.target(4.20,previous:10.40,playing:false,confirmedSeek:false)==4.20)
            check(pc.target(0,previous:4.20,playing:false,confirmedSeek:true)==0)
            check(pc.target(12,previous:0,playing:true,confirmedSeek:false)==12)
            check(pc.target(11.9,previous:12,playing:false,confirmedSeek:false)==11.9)
            pc.reset();check(pc.target(0,previous:0,playing:false,confirmedSeek:false)==0)
            check(ReadClock.presented(previous:1,target:9,elapsed:0.04,playing:true,freshSample:true)==9)
            check(abs(ReadClock.presented(previous:1,target:1.10,elapsed:0.04,playing:true,freshSample:true)-1.04)<0.025)
            check(Intro.mode(now:0,first:12)==0); check(Intro.mode(now:9.1,first:12)==3)
            check(Intro.mode(now:10.1,first:12)==2); check(Intro.mode(now:11.1,first:12)==1); check(Intro.mode(now:12,first:12)==nil)
            check(YandexControls.scrubMatches(["управление таймкодом"],maximum:150,duration:150.3))
            check(!YandexControls.scrubMatches(["громкость"],maximum:150,duration:150.3))
            check(!YandexControls.scrubMatches(["управление таймкодом"],maximum:100,duration:150.3))
            check(YandexControls.wantedLabels(playing:true).contains("пауза")); check(!YandexControls.wantedLabels(playing:false).contains("пауза"))
            let morph=GlassMotion.step([Piece(at:0,text:"Раз"),Piece(at:0.5,text:"Два")],time:0.4)
            check(morph?.active==0 && morph?.next==1 && (morph?.blend ?? 0)>0 && (morph?.blend ?? 1)<1)
            check(GlassMotion.step([Piece(at:0,text:"Раз"),Piece(at:0.5,text:"Два")],time:0.5)?.active==1)
            check(GlassMotion.lerp(CGRect(x:0,y:0,width:20,height:30),CGRect(x:45,y:0,width:60,height:30),0.5).width==40)
            if let field=ProcessInfo.processInfo.environment["KARAOKE_TEST_SCRATCH"] {
                let folder=URL(fileURLWithPath:field,isDirectory:true)
                let beacon=folder.appendingPathComponent("transport-v1.json")
                let bytes=try! JSONSerialization.data(withJSONObject:["version":1,"at":Date().timeIntervalSince1970*1000])
                try! bytes.write(to:beacon)
                try! FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:beacon.path)
                check((try? MusicTransport.send("seek",for:s,to:16.5,base:folder))==true)
                let dest=folder.appendingPathComponent("control-v1.json")
                let sent=(try? JSONSerialization.jsonObject(with:Data(contentsOf:dest))) as? [String:Any]
                check(sent?["op"] as? String=="seek" && sent?["seconds"] as? Double==16.5)
            }
            check(SweepTiming.fill(1.25,from:1,to:2)==0.25)
            check(SweepTiming.fill(0.70,from:1,to:2)==0)
            check(SweepTiming.fill(2.40,from:1,to:2)==1)
            check(SweepTiming.moving(0.82,from:1,to:2))
            check(!SweepTiming.moving(0.72,from:1,to:2))
            check(VocalFill.fill(from:1,to:2,at:0.75)==0)
            check(VocalFill.fill(from:1,to:2,at:1.5)==0.5)
            check(VocalFill.fill(from:1,to:2,at:2.1)==1)
            let fake="<html><div data-lyrics-container=\"true\">Первая тестовая строка<br>Вторая &amp; третья.</div></html>"
            check(PlainGenius.parseHTML(fake)=="Первая тестовая строка\nВторая & третья.")
            check(!PlainGenius.allowed(URL(string:"https://genius.com.example.org/test-lyrics")!))
            check(PlainGenius.allowed(URL(string:"https://genius.com/Test-song-lyrics")!))
            check(PlainGenius.sameTitle("Новая новогодняя","Новая новогодняя (New Year’s Eve)"))
            check(!PlainGenius.sameTitle("Новая новогодняя","Новая новогодняя (Live)"))
            check(!PlainGenius.sameTitle("Новая новогодняя (Live)","Новая новогодняя"))
            check(!PlainGenius.sameTitle("Новая новогодняя","Старая новогодняя (New Year's Eve)"))
            check(!PlainGenius.sameTitle("ONE CALL","ONE CALL (Alternate)"))
            check(Match.metadataChanged(duration:311000,album:"альбом",now:s))
            check(!Match.metadataChanged(duration:120110,album:"альбом",now:s))
            check(Match.metadataChanged(duration:120000,album:"другой",now:s))
            check(VerifiedPage.match("SOFIA","Pepel Nahudi") != nil)
            check(VerifiedPage.match("SOFIA","Another artist") == nil)
            check(VerifiedPage.match("SOFIA (Remix)","Pepel Nahudi") == nil)
            check(VerifiedPage.badLRCLib("ONE CALL","Pepel Nahudi"));check(!VerifiedPage.badLRCLib("ONE CALL","Someone else"))
            let y=BrowserLyrics.marker+"{\"title\":\"Трек\",\"artist\":\"Артист\",\"url\":\"https://genius.com/Test-song-lyrics\",\"sentAt\":100000,\"lyrics\":\"Это вымышленные строки для теста\"}"
            check(BrowserLyrics.check(y,title:"Трек",artist:"Артист",now:100) != nil)
            check(BrowserLyrics.check(y,title:"Другой",artist:"Артист",now:100)==nil)
            check(BrowserLyrics.check(y,title:"Трек",artist:"Артист",now:710)==nil)
            check(BrowserLyrics.check(y.replacingOccurrences(of:"genius.com",with:"genius.com.invalid"),title:"Трек",artist:"Артист",now:100)==nil)
            check(VerifiedPage.match("ЮМОРИСТ","FACE")==VerifiedPage.face)
            check(VerifiedPage.match("ЮМОРИСТ","Someone else")==nil)
            print("PASS: matching, lyrics progression, playback position and browser import."); exit(0)
        }
    }
    var body:some Scene {
        WindowGroup("Караоке") {Panel()}
            .defaultSize(width:456,height:615)
            .defaultPosition(.center)
            .restorationBehavior(.disabled)
    }
}
