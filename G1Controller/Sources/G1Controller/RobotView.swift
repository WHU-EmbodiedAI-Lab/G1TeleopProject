import SceneKit
import SwiftUI
import simd

struct Part: Decodable {
    var name: String
    var parent: String?
    var xyz: [Float]?
    var rpy: [Float]?
    var axis: [Float]?
    var index: Int?
    var limits: [Double]?
    var dark: Bool?
    var offset: Int?, vertices: Int?, triangles: Int?
    static func file(_ ext: String) -> URL {
        let url = Bundle.main.url(forResource:"g1",withExtension:ext,subdirectory:"Model")
        return url ?? Bundle.module.url(forResource:"g1",withExtension:ext,subdirectory:"Model")!
    }
    static let all: [Part] = (try? JSONDecoder().decode([Part].self,from:Data(contentsOf:file("json")))) ?? []
    static let axes = all.filter { $0.index != nil }.sorted { $0.index! < $1.index! }
    func geometry(_ data: Data) -> SCNGeometry? {
        guard let offset, let vertices, let triangles else { return nil }
        let start = offset + vertices * 24
        let end = start + triangles * 6
        guard offset >= 0 && end <= data.count else { return nil }
        let positions = data.subdata(in:offset..<start)
        func source(_ semantic: SCNGeometrySource.Semantic, _ offset: Int) -> SCNGeometrySource {
            SCNGeometrySource(data:positions,semantic:semantic,vectorCount:vertices,usesFloatComponents:true,
                              componentsPerVector:3,bytesPerComponent:4,dataOffset:offset,dataStride:24)
        }
        let tri = SCNGeometryElement(data:data.subdata(in:start..<end),primitiveType:.triangles,
                                     primitiveCount:triangles,bytesPerIndex:2)
        return SCNGeometry(sources:[source(.vertex,0),source(.normal,12)],elements:[tri])
    }
}
private typealias Vec = SIMD3<Float>
private let xAxis = Vec(1,0,0), yAxis = Vec(0,1,0), zAxis = Vec(0,0,1)
private func orientation(_ r: [Float]) -> simd_quatf {
    simd_quatf(angle:r[2],axis:zAxis) * simd_quatf(angle:r[1],axis:yAxis) * simd_quatf(angle:r[0],axis:xAxis)
}

struct Orbit {
    let azimuth: Float, tilt: Float
    func moved(horizontal: CGFloat, vertical: CGFloat) -> Orbit {
        let a = azimuth - Float(horizontal) * 0.008
        return Orbit(azimuth:a.truncatingRemainder(dividingBy:2 * .pi),
                     tilt:min(1.10,max(-0.70,tilt-Float(vertical) * 0.008)))
    }
}

final class BodyRenderer: SCNView {
    private let frameNode = SCNNode(), lens = SCNNode()
    private var actuators = [(Int,SCNNode,Vec)]()
    // Finger links have no URDF joint indices; drive them from the 6 motor
    // positions per side. Each rotator bends around the link's local Y axis.
    private var fingerLinks = [(SCNNode,Int,Int,Float)]()
    private var previous: [Double] = []
    private var lastRPY: [Double] = []
    private var azimuth: Float = -0.40
    private var tilt: Float = 0.10
    private var scale: Double = 0.825
    private var lastReset = 0
    private var original: (Float,Float,NSPoint)?
    private var stance = "全身"
    private let floorGroup = SCNNode()
    private var links = [String:SCNNode]()
    private let porcelain = SCNMaterial(), graphite = SCNMaterial(), hand = SCNMaterial()

    override init(frame: NSRect, options: [String:Any]? = nil) {
        super.init(frame:frame,options:options)
        let scene = SCNScene()
        self.scene = scene
        backgroundColor = .clear
        scene.background.contents = NSColor.clear
        autoenablesDefaultLighting = false
        antialiasingMode = .multisampling4X
        preferredFramesPerSecond = 30
        scene.rootNode.addChildNode(frameNode)
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.zNear = 0.1
        camera.zFar = 30
        lens.camera = camera
        scene.rootNode.addChildNode(lens)
        pointOfView = lens
        func light(_ loc: Vec, _ strength: CGFloat, _ color: NSColor, _ ambient: Bool = false) {
            let node = SCNNode()
            let l = SCNLight()
            l.type = ambient ? .ambient : .directional
            l.color = color
            l.intensity = strength
            node.light = l
            scene.rootNode.addChildNode(node)
            node.simdPosition = loc
            node.simdLook(at:Vec.zero,up:zAxis,localFront:Vec(0,0,-1))
        }
        light(Vec(3,3,6),870,.white)
        light(Vec(-2,-2,1),670,NSColor(srgbRed:0.72,green:0.85,blue:1,alpha:1))
        light(Vec(2,-4,0.5),320,NSColor(srgbRed:0.82,green:0.89,blue:1,alpha:1))
        light(Vec(1,-1,2),330,NSColor(white:0.85,alpha:1),true)
        func finish(_ m: SCNMaterial,_ color: NSColor,_ shine: CGFloat) {
            m.lightingModel = .blinn
            m.diffuse.contents = color
            m.specular.contents = NSColor(white:0.8,alpha:1)
            m.shininess = shine
            m.isDoubleSided = true
        }
        finish(porcelain,NSColor(srgbRed:0.76,green:0.80,blue:0.86,alpha:1),0.64)
        finish(graphite,NSColor(srgbRed:0.086,green:0.109,blue:0.16,alpha:1),0.88)
        finish(hand,NSColor(srgbRed:0.37,green:0.43,blue:0.51,alpha:1),0.5)
        if let data = try? Data(contentsOf:Part.file("bin")) {
            var bases = [String:SCNNode]()
            for part in Part.all {
                let base = SCNNode()
                if let xyz = part.xyz { base.simdPosition = Vec(xyz) }
                if let rpy = part.rpy { base.simdOrientation = orientation(rpy) }
                let body = SCNNode(geometry:part.geometry(data))
                body.name = part.name
                let finger = ["_tip","_base_","_distal","_proximal","metacarpal"].contains { part.name.contains($0) }
                body.geometry?.materials = [part.dark == true ? graphite : (finger ? hand : porcelain)]
                base.addChildNode(body)
                links[part.name] = body
                bases[part.name] = base
                if let index=part.index, let axis=part.axis { actuators.append((index,body,Vec(axis))) }
            }
            for part in Part.all {
                guard let base = bases[part.name] else { continue }
                (part.parent.flatMap { links[$0] } ?? frameNode).addChildNode(base)
            }
            // Finger chains have no URDF joint indices; drive them from the 6
            // motor positions per side. Each rotator bends around its local Y
            // axis, inserted between the link base and its geometry.
            func finger(_ side: Int, _ prefix: String, _ motor: Int, _ joints: [(String,Float)]) {
                for (name, fraction) in joints {
                    guard let body = links[prefix + name], let base = body.parent else { continue }
                    let rotator = SCNNode()
                    base.addChildNode(rotator)
                    rotator.addChildNode(body)
                    fingerLinks.append((rotator, side, motor, Float(fraction)))
                }
            }
        }
        // The source URDF omits the sensor housing and waist shroud.
        // These inserts are visual only, never used as collision geometry.
        func shell(_ name:String, _ center:Vec, _ size:Vec, _ material:SCNMaterial) {
            let sphere = SCNSphere(radius:1)
            sphere.materials = [material]
            let node = SCNNode(geometry:sphere)
            node.simdScale = size
            node.simdPosition = center
            links[name]?.addChildNode(node)
        }
        shell("head_link",Vec(0.007,0,0.443),Vec(0.059,0.048,0.068),graphite)
        shell("waist_yaw_link",Vec(0,0,0.032),Vec(0.054,0.064,0.054),graphite)
        let lensStrip=SCNMaterial()
        lensStrip.lightingModel = .constant
        lensStrip.diffuse.contents = NSColor(srgbRed:0.34,green:0.77,blue:1,alpha:1)
        shell("head_link",Vec(0.065,0,0.449),Vec(0.002,0.015,0.002),lensStrip)
        scene.rootNode.addChildNode(floorGroup)
        floorGroup.simdPosition = Vec(0,0,-0.788)
        for radius in [0.215,0.338,0.478] {
            let ring = SCNTorus(ringRadius:radius,pipeRadius:0.0012)
            ring.ringSegmentCount = 160
            ring.firstMaterial?.lightingModel = .constant
            ring.firstMaterial?.diffuse.contents = NSColor(srgbRed:0.32,green:0.57,blue:0.88,alpha:0.36)
            let node = SCNNode(geometry:ring)
            node.eulerAngles.x = .pi/2
            floorGroup.addChildNode(node)
        }
        let shadow = NSImage(size:NSSize(width:256,height:256),flipped:false) { r in
            let ink = NSColor(srgbRed:0.05,green:0.14,blue:0.3,alpha:0.4)
            NSGradient(starting:ink,ending:ink.withAlphaComponent(0))?.draw(in:r,relativeCenterPosition:.zero)
            return true
        }
        let plane = SCNPlane(width:0.55,height:0.66)
        plane.firstMaterial?.diffuse.contents = shadow
        plane.firstMaterial?.lightingModel = .constant
        plane.firstMaterial?.writesToDepthBuffer = false
        floorGroup.addChildNode(SCNNode(geometry:plane))
        aim()
    }
    required init?(coder: NSCoder) { fatalError("Programmatic scene only") }
    private func aim() {
        let focus = Vec(0,0,stance=="全身" ? -0.095 : 0.186)
        let direction = Vec(cos(azimuth)*cos(tilt),sin(azimuth)*cos(tilt),sin(tilt))
        lens.simdPosition = focus + direction*4
        lens.simdLook(at:focus,up:zAxis,localFront:Vec(0,0,-1))
        lens.camera?.orthographicScale = scale
        needsDisplay = true
    }
    // A two-finger pan arrives as high-resolution scroll events even when
    // no button is down. Only this NSView consumes them, not adjacent lists.
    override func scrollWheel(with e: NSEvent) {
        guard e.momentumPhase.isEmpty, e.phase != .cancelled else { return }
        let unit: CGFloat = e.hasPreciseScrollingDeltas ? 1.0 : 8.0
        pan(horizontal:e.scrollingDeltaX * unit, vertical:e.scrollingDeltaY * unit)
    }
    private func pan(horizontal:CGFloat, vertical:CGFloat) {
        let orbit = Orbit(azimuth:azimuth,tilt:tilt).moved(horizontal:horizontal,vertical:vertical)
        azimuth = orbit.azimuth
        tilt = orbit.tilt
        aim()
    }
    override func mouseDown(with e: NSEvent) {
        original = (azimuth,tilt,e.locationInWindow)
    }
    override func mouseDragged(with e: NSEvent) {
        guard let (a,t,p)=original else { return }
        azimuth = a
        tilt = t
        pan(horizontal:e.locationInWindow.x-p.x,vertical:e.locationInWindow.y-p.y)
    }
    override func mouseUp(with e:NSEvent) { original = nil }
    override func magnify(with e: NSEvent) {
        scale = min(2.7,max(0.34,scale*(1-e.magnification)))
        aim()
    }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.openHand) }

    func display(q:[Double],rpy:[Double],fingers:[Double]?,focus:String,reset:Int) {
        if reset != lastReset || focus != stance {
            lastReset = reset
            stance = focus
            tilt = 0.10
            azimuth = -0.40
            scale = stance == "全身" ? 0.825 : 0.51
            aim()
        }
        guard q != previous || rpy != lastRPY else { return }
        previous = q
        lastRPY = rpy
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        if rpy.count == 3 { frameNode.simdOrientation = orientation(rpy.map(Float.init)) }
        for (i,node,axis) in actuators where q.indices.contains(i) {
            node.simdOrientation = simd_quatf(angle:Float(q[i]),axis:axis)
        }
        if let fingers, fingers.count == 12 {
            for (rotator, side, motor, span) in fingerLinks {
                let position = Float(fingers[side * 6 + motor])
                rotator.simdOrientation = simd_quatf(angle: max(0, position) * span, axis: Vec(0, 1, 0))
            }
        }
        SCNTransaction.commit()
        needsDisplay = true
    }
}
struct RobotView: NSViewRepresentable {
    let q:[Double],rpy:[Double],fingers:[Double]?,focus:String, reset:Int
    func makeNSView(context:Context) -> BodyRenderer { BodyRenderer(frame:.zero) }
    func updateNSView(_ view:BodyRenderer,context:Context) {
        view.display(q:q,rpy:rpy,fingers:fingers,focus:focus,reset:reset)
    }
}
