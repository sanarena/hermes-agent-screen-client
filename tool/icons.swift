import AppKit
func icon(_ size:Int,_ ios:Bool=false)->Data {
 let alpha: CGImageAlphaInfo = ios ? .noneSkipLast : .premultipliedLast
 let c = CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:0,
                   space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:alpha.rawValue)!
 NSGraphicsContext.saveGraphicsState()
 NSGraphicsContext.current=NSGraphicsContext(cgContext:c,flipped:false)
 let scale=CGFloat(size)/1024
 c.scaleBy(x:scale,y:scale)
 // Keep the 44-point geometry shared with ScreenMark in lib/design.dart.
 let frame = ios ? NSRect(x:0,y:0,width:1024,height:1024) : NSRect(x:64,y:64,width:896,height:896)
 let radius:CGFloat = ios ? 0 : 210
 let gradient = NSGradient(colors: [
  NSColor(srgbRed:0.773,green:0.749,blue:1,alpha:1),
  NSColor(srgbRed:0.541,green:0.471,blue:1,alpha:1),
  NSColor(srgbRed:0.325,green:0.255,blue:0.796,alpha:1)
 ])!
 gradient.draw(in:NSBezierPath(roundedRect:frame,xRadius:radius,yRadius:radius),angle:-45)
 c.translateBy(x:64,y:960)
 c.scaleBy(x:896.0/44,y:-896.0/44)
 c.setStrokeColor(NSColor.white.cgColor)
 c.setFillColor(NSColor.white.cgColor)
 c.setLineCap(.round)
 c.setLineWidth(2.6)
 c.move(to:CGPoint(x:12,y:26))
 c.addLine(to:CGPoint(x:11,y:26))
 c.addQuadCurve(to:CGPoint(x:8,y:23),control:CGPoint(x:8,y:26))
 c.addLine(to:CGPoint(x:8,y:14))
 c.addQuadCurve(to:CGPoint(x:11,y:11),control:CGPoint(x:8,y:11))
 c.addLine(to:CGPoint(x:25,y:11))
 c.addQuadCurve(to:CGPoint(x:28,y:14),control:CGPoint(x:28,y:11))
 c.strokePath()
 c.addPath(CGPath(roundedRect:CGRect(x:15,y:18,width:21,height:15),cornerWidth:3.5,cornerHeight:3.5,transform:nil))
 c.strokePath()
 c.fillEllipse(in:CGRect(x:28.7,y:25.9,width:3.6,height:3.6))
 NSGraphicsContext.restoreGraphicsState()
 let data = NSMutableData()
 let png = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
 CGImageDestinationAddImage(png, c.makeImage()!, nil)
 precondition(CGImageDestinationFinalize(png))
 return data as Data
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
for factor in 1...3 {
 let suffix = factor == 1 ? "" : "@\(factor)x"
 let name = "ios/Runner/Assets.xcassets/LaunchImage.imageset/LaunchImage" + suffix + ".png"
 try! icon(88*factor).write(to:URL(fileURLWithPath:name))
}
for (density,s) in ["mdpi":48,"hdpi":72,"xhdpi":96,"xxhdpi":144,"xxxhdpi":192] {
 try! icon(s).write(to:URL(fileURLWithPath:"android/app/src/main/res/mipmap-"+density+"/ic_launcher.png"))
}
let image=icon(256)
var ico=Data([0,0,1,0,1,0,0,0,0,0,1,0,32,0])
for val in [image.count,22]{var n=UInt32(val).littleEndian;ico.append(Data(bytes:&n,count:4))}
ico.append(image)
try! ico.write(to:URL(fileURLWithPath:"windows/runner/resources/app_icon.ico"))
try! image.write(to: URL(fileURLWithPath:"linux/runner/hermes-screens.png"))
