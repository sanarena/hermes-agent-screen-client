#!/bin/bash
set -eu
products="$PWD/build/macos/Build/Products/Release"
mkdir -p build/qa
{
  echo 'import Cocoa'
  echo 'import FlutterMacOS'
  sed -n '/^enum ScreenClipboard/,/^}/p' macos/Runner/MainFlutterWindow.swift
  cat <<'SWIFT'
let board = NSPasteboard.withUniqueName()
defer { board.releaseGlobally() }
let png = try Data(contentsOf:URL(fileURLWithPath:"macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png"))
let call = FlutterMethodCall(methodName:"writeMedia",arguments:["kind":"png","bytes":FlutterStandardTypedData(bytes:png)])
ScreenClipboard.handle(call, { precondition($0 == nil) }, board)
precondition(board.data(forType:.png)==png)
var reads = 0
func check() {
  ScreenClipboard.handle(FlutterMethodCall(methodName:"readMedia",arguments:nil), { reply in
    precondition((reply as? FlutterStandardTypedData)?.data==png)
    reads += 1
  }, board)
}
check()
let url = URL(string:board.string(forType:.fileURL)!)!
try FileManager.default.removeItem(at:url)
board.clearContents()
board.setData(png,forType:.png)
check()
precondition(reads==2)
let before = board.changeCount
func writeInline(_ count:Int, expectWrite:Bool) {
  let inline = FlutterMethodCall(methodName:"writeInline",arguments:[
    "kind":"png", "bytes":FlutterStandardTypedData(bytes:png), "count":count, "viewer":false])
  ScreenClipboard.handle(inline, { value in
    if expectWrite { precondition(value as? Int == board.changeCount) }
    else { precondition(value == nil) }
  }, board)
}
writeInline(before, expectWrite:true)
precondition(board.string(forType:.fileURL)==nil)
let after = board.changeCount
precondition(after != before)
writeInline(before, expectWrite:false)
precondition(board.changeCount==after)
ScreenClipboard.handle(FlutterMethodCall(methodName:"readInline",arguments:nil), { reply in
  precondition((reply as? FlutterStandardTypedData)?.data==png)
}, board)
print("Native macOS file, PNG, inline sync and stale revision tests passed")
SWIFT
} > build/qa/clipboard.swift
xcrun swiftc -F "$products" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$products" build/qa/clipboard.swift -o build/qa/testclipboard
build/qa/testclipboard
