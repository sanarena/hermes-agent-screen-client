import AppKit
func icon(_ size:Int,_ ios:Bool=false)->Data {
 let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:size,pixelsHigh:size,bitsPerSample:8,samplesPerPixel:ios ? 3 : 4,hasAlpha:!ios,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
 NSGraphicsContext.saveGraphicsState()
 NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
 let scale=CGFloat(size)/1024
 let c=NSGraphicsContext.current!.cgContext
 c.scaleBy(x:scale,y:scale)
 let dark=NSColor(srgbRed:0.045,green:0.095,blue:0.16,alpha:1)
 let mint=NSColor(srgbRed:0.39,green:0.95,blue:0.79,alpha:1)
 let blue=NSColor(srgbRed:0.24,green:0.56,blue:0.97,alpha:1)
 let box=ios ? NSRect(x:0,y:0,width:1024,height:1024) : NSRect(x:45,y:45,width:934,height:934)
 NSGradient(starting:mint,ending:blue)!.draw(in:NSBezierPath(roundedRect:box,xRadius:ios ? 0:217,yRadius:ios ? 0:217),angle:-65)
 dark.set()
 func rect(_ x:Int,_ y:Int,_ w:Int,_ h:Int,_ r:CGFloat)->NSBezierPath {
  NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:r,yRadius:r)
 }
 let screen=rect(209,369,606,372,59)
 screen.lineWidth=65; screen.stroke()
 rect(343,214,338,62,31).fill()
 rect(479,240,66,125,8).fill()
 let arrow=NSBezierPath()
 arrow.move(to:NSPoint(x:405,y:637));arrow.line(to:NSPoint(x:488,y:555));arrow.line(to:NSPoint(x:405,y:473))
 arrow.lineWidth=52;arrow.lineJoinStyle = .round;arrow.lineCapStyle = .round;arrow.stroke()
 rect(528,450,125,51,24).fill()
 NSGraphicsContext.restoreGraphicsState()
 return rep.representation(using:.png,properties:[:])!
}
for platform in ["macos","ios"] {
 let path=platform+"/Runner/Assets.xcassets/AppIcon.appiconset/"
 let dict=try! JSONSerialization.jsonObject(with: Data(contentsOf:URL(fileURLWithPath:path+"Contents.json"))) as! [String:Any]
 for row in dict["images"] as! [[String:Any]]{
  guard let file=row["filename"] as? String else{continue}
  let size=Double((row["size"] as! String).split(separator:"x")[0])!
  let mult=Double((row["scale"] as! String).prefix(1))!
  try! icon(Int(size*mult),platform=="ios").write(to:URL(fileURLWithPath:path+file))
 }
}
for (density,s) in ["mdpi":48,"hdpi":72,"xhdpi":96,"xxhdpi":144,"xxxhdpi":192] {
 try! icon(s).write(to:URL(fileURLWithPath:"android/app/src/main/res/mipmap-"+density+"/ic_launcher.png"))
}
let image=icon(256)
var ico=Data([0,0,1,0,1,0,0,0,0,0,1,0,32,0])
for val in [image.count,22]{var n=UInt32(val).littleEndian;ico.append(Data(bytes:&n,count:4))}
ico.append(image)
try! ico.write(to:URL(fileURLWithPath:"windows/runner/resources/app_icon.ico"))
