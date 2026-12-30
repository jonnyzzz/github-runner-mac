// Prints "x,y,w,h" (points, top-left origin, as `screencapture -R` takes it) of the union
// of the on-screen windows of process PID: for Runner Octopus with its menu open, the
// menu bar icon and the menu. Used by the tray workflow to crop the README screenshot.
//
//   swift window-bounds.swift PID [PADDING]
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count >= 2, let pid = Int32(args[1]) else {
    FileHandle.standardError.write("usage: window-bounds.swift PID [PADDING]\n".data(using: .utf8)!)
    exit(2)
}
let pad = args.count >= 3 ? Double(args[2]) ?? 12 : 12
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
var bounds = CGRect.null
for w in windows where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
    if let d = w[kCGWindowBounds as String] as? NSDictionary,
       let r = CGRect(dictionaryRepresentation: d), r.width > 1, r.height > 1 {
        bounds = bounds.union(r)
    }
}
guard !bounds.isNull else {
    FileHandle.standardError.write("no on-screen windows for pid \(pid)\n".data(using: .utf8)!)
    exit(1)
}
let main = CGDisplayBounds(CGMainDisplayID())
bounds = bounds.insetBy(dx: -pad, dy: -pad).intersection(main)
print("\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width)),\(Int(bounds.height))")
