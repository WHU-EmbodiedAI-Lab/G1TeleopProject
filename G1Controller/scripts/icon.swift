import AppKit
let out = CommandLine.arguments[1]
let image = NSImage(size:NSSize(width:1024,height:1024),flipped:false) { _ in
    typealias C = NSColor
    func rgb(_ hex:Int) -> C {
        C(srgbRed:CGFloat((hex >> 16)&255)/255,green:CGFloat((hex >> 8)&255)/255,
          blue:CGFloat(hex&255)/255,alpha:1)
    }
    func draw(_ box:NSRect,_ radius:CGFloat,_ a:Int,_ b:Int,_ angle:CGFloat = -90) {
        let p = NSBezierPath(roundedRect:box,xRadius:radius,yRadius:radius)
        NSGradient(starting:rgb(a),ending:rgb(b))!.draw(in:p,angle:angle)
    }
    draw(NSRect(x:80,y:80,width:864,height:864),200,0x6ad4ff,0x0053ed,-72)
    draw(NSRect(x:89,y:89,width:846,height:846),195,0x39b8ff,0x0845df)
    let shadow=NSShadow()
    shadow.shadowBlurRadius=38
    shadow.shadowOffset=NSSize(width:0,height:-20)
    shadow.shadowColor=C.black.withAlphaComponent(0.26)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    draw(NSRect(x:233,y:212,width:558,height:595),245,0xffffff,0xb1cae2)
    NSGraphicsContext.restoreGraphicsState()
    draw(NSRect(x:262,y:240,width:500,height:554),230,0xf7feff,0xeff5ff)
    draw(NSRect(x:218,y:330,width:588,height:389),183,0x7087a8,0xbccde4)
    draw(NSRect(x:226,y:339,width:572,height:374),177,0x213660,0x081733)
    draw(NSRect(x:253,y:455,width:518,height:242),121,0x4d628b,0x142445)
    for x in [366,600] {
        draw(NSRect(x:x,y:466,width:58,height:114),29,0xb7faff,0x19c0ff)
    }
    return true
}
guard let d=image.tiffRepresentation,let bitmap=NSBitmapImageRep(data:d),
      let png=bitmap.representation(using:.png,properties:[:]) else { fatalError() }
try png.write(to:URL(fileURLWithPath:out))
