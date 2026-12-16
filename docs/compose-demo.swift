import AppKit
import CoreGraphics
let dir=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let n=1280, h=720
let chapters:[(String,String,String,String)] = [
 ("КАРАОКЕ ДЛЯ MAC","Слова идут\nза песней","Одно окно для Яндекс Музыки и Spotify.","playing"),
 ("01  ·  ВСТУПЛЕНИЕ","Успей вступить","Точки на проигрыше, затем отсчёт перед первой строкой.","intro"),
 ("01  ·  ВСТУПЛЕНИЕ","Успей вступить","Точки на проигрыше, затем отсчёт перед первой строкой.","count"),
 ("02  ·  ТЕКСТ","Не теряй строку","При точных таймингах подсвечиваются отдельные слова.","playing"),
 ("03  ·  ПЛЕЕР","Не переключай\nокна","Пауза и перемотка. Нажми на строку, чтобы вернуться к ней.","pause"),
 ("04  ·  УСТАНОВКА","Одно\nприложение","Выбери плеер в меню. Для Яндекс Музыки помощник уже внутри.","playing")
]
let ink=NSColor(srgbRed:0.93,green:0.95,blue:0.98,alpha:1)
let mint=NSColor(srgbRed:0.62,green:0.88,blue:0.78,alpha:1)
let muted=NSColor(srgbRed:0.58,green:0.64,blue:0.7,alpha:1)
func draw(_ t:String,_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ ht:CGFloat,_ size:CGFloat,_ weight:NSFont.Weight,_ c:NSColor) {
 let ps=NSMutableParagraphStyle()
 ps.lineBreakMode = .byWordWrapping
 ps.lineSpacing = size>40 ? -2 : 5
 (t as NSString).draw(with:NSRect(x:x,y:y,width:w,height:ht),options:[.usesLineFragmentOrigin,.usesFontLeading],
 attributes:[.font:NSFont.systemFont(ofSize:size,weight:weight),.foregroundColor:c,.paragraphStyle:ps])
}
for (i,c) in chapters.enumerated() {
 guard let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:h,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
 let ctxt=NSGraphicsContext(bitmapImageRep:bitmap) else {exit(2)}
 NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current=ctxt
 let bounds=NSRect(x:0,y:0,width:n,height:h)
 NSGradient(starting:NSColor(srgbRed:0.059,green:0.073,blue:0.098,alpha:1),ending:NSColor(srgbRed:0.113,green:0.165,blue:0.174,alpha:1))!.draw(in:bounds,angle:18)
 NSColor.white.withAlphaComponent(0.12).setFill(); NSBezierPath(rect:NSRect(x:78,y:649,width:1124,height:1)).fill()
 draw(c.0,86,589,610,26,16,.semibold,mint)
 draw(c.1,83,320,640,185,69,.heavy,ink)
 draw(c.2,88,209,525,110,29,.regular,muted)
 draw("КАРАОКЕ   /   ПРЕДВАРИТЕЛЬНАЯ СБОРКА",88,52,630,22,14,.semibold,muted)
 draw("Синтетическое демо",972,52,260,22,14,.medium,muted)
 let box=NSRect(x:770,y:96,width:385,height:519)
 if let shot=NSImage(contentsOf:dir.appendingPathComponent(c.3+".png")) {
   NSGraphicsContext.saveGraphicsState()
   let shadow=NSShadow();shadow.shadowColor = NSColor.black.withAlphaComponent(0.65);shadow.shadowOffset=NSSize(width:0,height:-14);shadow.shadowBlurRadius=36;shadow.set()
   NSColor.black.setFill(); NSBezierPath(roundedRect:box,xRadius:25,yRadius:25).fill()
   NSGraphicsContext.restoreGraphicsState()
   NSGraphicsContext.saveGraphicsState()
   NSBezierPath(roundedRect:box,xRadius:25,yRadius:25).addClip()
   shot.draw(in:box)
   NSGraphicsContext.restoreGraphicsState()
   NSColor.white.withAlphaComponent(0.2).setStroke(); let p=NSBezierPath(roundedRect:box,xRadius:25,yRadius:25);p.lineWidth=1;p.stroke()
 } else {exit(3)}
 NSGraphicsContext.restoreGraphicsState()
 guard let png=bitmap.representation(using:.png,properties:[:]) else {exit(4)}
 try png.write(to:dir.appendingPathComponent("card-\(i).png"))
}
