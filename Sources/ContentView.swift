import SwiftUI
import PencilKit
import PhotosUI
import QuickLook
import UniformTypeIdentifiers
import Combine

// ============================================================
// 閲覧モード付きボード 第6版（ファイル操作と書き出し）
// ・ボードの新規 / 開く / 複製 / 名前変更 / 削除、ボードファイルの書き出しと読み込み
// ・書き出し：PNG、JPEG、PDF、パワーポイント（1シーン = 1スライド）
// ・標準の長押しメニュー（Select All / Insert Space）を出さない
// ・部品を選んだままレイヤーを選ぶと、その部品がそのレイヤーへ移る
// --- 以下は第5版まで ---
// ・レイヤーの追加 / 削除 / 並べ替え / 表示切替 / 名前変更
// ・各レイヤーが手書きと部品の両方を持つ。描き込むのは「作業レイヤー」1枚
// ・重なり順の操作は同じレイヤーの中だけで効く
// --- 以下は第4版まで ---
// ・回転、反転、縦横の自由な伸縮、トリミング、四隅のつまみ、長押しメニュー
// ・回転、反転、縦横の自由な伸縮、トリミング
// ・コピー / カット / 貼り付け、重なり順4種
// ・PDFも写真と同じ普通の部品として扱う
// ・拡大窓の高速化（動かしている間は軽い表示、止まるとくっきり）
// --- 以下は第3版まで ---
// ・第2版の全機能
// ・PDFの読み込み（拡大してもくっきり）
// ・キャンバスを 40000×40000 に拡大（旧データは自動で中央へ移動）
// ・部品のロック、写真とPDFは縦横比を保って拡大縮小
// ・描画 / 閲覧モード、長方形の拡大窓（1〜5倍）
// ・テキスト、図形、付箋、表、写真、ファイル添付、コネクタ線
// ・複数ボード、ボード名変更、シーン、拡大率、ドット方眼
// ・取り消し / やり直し、PNG / PDF 書き出し
// ============================================================

// MARK: - データ

enum ItemKind: String, Codable {
    case text, shape, sticky, image, table, file, pdf
}

enum ShapeKind: String, Codable, CaseIterable {
    case rectangle, roundedRect, ellipse, triangle, diamond, star, line, arrow

    var label: String {
        switch self {
        case .rectangle: return "四角形"
        case .roundedRect: return "角丸四角形"
        case .ellipse: return "円・楕円"
        case .triangle: return "三角形"
        case .diamond: return "ひし形"
        case .star: return "星"
        case .line: return "線"
        case .arrow: return "矢印"
        }
    }

    var symbol: String {
        switch self {
        case .rectangle: return "rectangle"
        case .roundedRect: return "app"
        case .ellipse: return "circle"
        case .triangle: return "triangle"
        case .diamond: return "diamond"
        case .star: return "star"
        case .line: return "minus"
        case .arrow: return "arrow.right"
        }
    }
}

struct BoardItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: ItemKind
    var frame: CGRect
    var text: String = ""
    var fontSize: CGFloat = 24
    var colorHex: String = "1C1C1E"
    var shape: ShapeKind = .rectangle
    var fileRef: String? = nil
    var displayName: String? = nil
    var rows: Int = 3
    var cols: Int = 3
    var cells: [String] = []
    // ここから下は第3版で追加。古い保存データに無いので必ず Optional にする
    var page: Int? = nil
    var locked: Bool? = nil
    // 第4版で追加（同じく Optional）
    var rotation: CGFloat? = nil
    var flipH: Bool? = nil
    var flipV: Bool? = nil
    var crop: CGRect? = nil
    var freeAspect: Bool? = nil
    // 第5版で追加。どのレイヤーに属するか
    var layer: UUID? = nil
}

struct BoardLayer: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var visible: Bool = true
}

enum BoardGeometry {
    static func rotateVector(_ v: CGPoint, by a: CGFloat) -> CGPoint {
        if a == 0 {
            return v
        }
        return CGPoint(x: v.x * cos(a) - v.y * sin(a), y: v.x * sin(a) + v.y * cos(a))
    }

    static func rotate(_ p: CGPoint, around c: CGPoint, by a: CGFloat) -> CGPoint {
        let v = rotateVector(CGPoint(x: p.x - c.x, y: p.y - c.y), by: a)
        return CGPoint(x: c.x + v.x, y: c.y + v.y)
    }

    static func normalizeAngle(_ a: CGFloat) -> CGFloat {
        var r = a.truncatingRemainder(dividingBy: 2 * CGFloat.pi)
        if r > CGFloat.pi {
            r -= 2 * CGFloat.pi
        }
        if r <= -CGFloat.pi {
            r += 2 * CGFloat.pi
        }
        return r
    }
}

extension BoardItem {
    var angle: CGFloat {
        rotation ?? 0
    }

    var centerPoint: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }

    var isLocked: Bool {
        locked ?? false
    }

    /// 元画像のうち表示する範囲（0〜1 の割合）
    var cropRect: CGRect {
        guard let c = crop, c.width > 0.001, c.height > 0.001 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return c
    }

    var isTransformed: Bool {
        angle != 0 || (flipH ?? false) || (flipV ?? false)
    }

    /// 回転と反転（部品の中心が基準）
    var visualTransform: CGAffineTransform {
        CGAffineTransform(rotationAngle: angle)
            .scaledBy(x: (flipH ?? false) ? -1 : 1, y: (flipV ?? false) ? -1 : 1)
    }

    /// 回転後の見た目を囲む長方形
    var visualBounds: CGRect {
        if angle == 0 {
            return frame
        }
        let c = centerPoint
        let t = CGAffineTransform(translationX: c.x, y: c.y)
            .rotated(by: angle)
            .translatedBy(x: -c.x, y: -c.y)
        return frame.applying(t)
    }

    /// 原稿上の点を、回転前の部品の座標に直す
    func toLocal(_ p: CGPoint) -> CGPoint {
        BoardGeometry.rotate(p, around: centerPoint, by: -angle)
    }

    func toWorld(_ p: CGPoint) -> CGPoint {
        BoardGeometry.rotate(p, around: centerPoint, by: angle)
    }
}

struct BoardConnector: Codable, Identifiable, Equatable {
    var id = UUID()
    var from: UUID
    var to: UUID
}

struct BoardScene: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var center: CGPoint
    var zoom: CGFloat
}

struct BoardData: Codable, Equatable {
    var items: [BoardItem] = []
    var connectors: [BoardConnector] = []
    var scenes: [BoardScene] = []
    var showGrid: Bool = true
    // 第3版で追加。nil のボードは旧キャンバス（6000×6000）の座標
    var canvasVersion: Int? = nil
    // 第5版で追加。配列の先頭がいちばん下、末尾がいちばん上のレイヤー
    var layers: [BoardLayer]? = nil
    var activeLayer: UUID? = nil
}

extension BoardData {
    var layerList: [BoardLayer] {
        layers ?? []
    }

    /// 部品が属するレイヤー。記録が無い・消えたレイヤーを指している場合は、いちばん下のレイヤー扱い
    func layerID(of item: BoardItem) -> UUID? {
        let list = layerList
        if let l = item.layer, list.contains(where: { $0.id == l }) {
            return l
        }
        return list.first?.id
    }

    func isLayerVisible(_ id: UUID?) -> Bool {
        guard let id = id else { return true }
        return layerList.first(where: { $0.id == id })?.visible ?? true
    }
}

struct BoardMeta: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var modified: Date
}

struct PaletteColor: Identifiable {
    let name: String
    let hex: String
    var id: String { hex }
}

let boardPalette: [PaletteColor] = [
    PaletteColor(name: "黒", hex: "1C1C1E"),
    PaletteColor(name: "グレー", hex: "8E8E93"),
    PaletteColor(name: "赤", hex: "FF3B30"),
    PaletteColor(name: "オレンジ", hex: "FF9500"),
    PaletteColor(name: "黄", hex: "FFE66D"),
    PaletteColor(name: "緑", hex: "34C759"),
    PaletteColor(name: "青", hex: "007AFF"),
    PaletteColor(name: "紫", hex: "AF52DE"),
    PaletteColor(name: "白", hex: "FFFFFF")
]

extension UIColor {
    convenience init(hex: String) {
        let v = UInt64(hex, radix: 16) ?? 0
        self.init(
            red: CGFloat((v >> 16) & 0xFF) / 255,
            green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255,
            alpha: 1
        )
    }

    /// この色の上に載せても読める文字色
    var contrastingText: UIColor {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        let l = 0.299 * r + 0.587 * g + 0.114 * b
        return l > 0.6 ? UIColor(white: 0.1, alpha: 1) : UIColor.white
    }
}

// MARK: - 保存

enum BoardStore {
    static var docs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var root: URL {
        let url = docs.appendingPathComponent("Boards", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func dir(_ id: UUID) -> URL {
        let url = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func fileURL(_ name: String, board: UUID) -> URL {
        dir(board).appendingPathComponent(name)
    }

    static func loadIndex() -> [BoardMeta] {
        let url = root.appendingPathComponent("index.json")
        guard let d = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([BoardMeta].self, from: d) else {
            return []
        }
        return list
    }

    static func saveIndex(_ list: [BoardMeta]) {
        let url = root.appendingPathComponent("index.json")
        if let d = try? JSONEncoder().encode(list) {
            try? d.write(to: url, options: .atomic)
        }
    }

    static func loadData(_ id: UUID) -> BoardData {
        let url = fileURL("board.json", board: id)
        guard let d = try? Data(contentsOf: url) else {
            return BoardData()
        }
        guard let data = try? JSONDecoder().decode(BoardData.self, from: d) else {
            // 読めなかった場合は上書きで失わないよう、控えを残しておく
            let backup = fileURL("board-backup-\(Int(Date().timeIntervalSince1970)).json", board: id)
            try? d.write(to: backup, options: .atomic)
            return BoardData()
        }
        return data
    }

    static func saveData(_ data: BoardData, id: UUID) {
        if let d = try? JSONEncoder().encode(data) {
            try? d.write(to: fileURL("board.json", board: id), options: .atomic)
        }
    }

    static func loadDrawing(_ id: UUID) -> PKDrawing {
        let url = fileURL("drawing.data", board: id)
        guard let d = try? Data(contentsOf: url),
              let drawing = try? PKDrawing(data: d) else {
            return PKDrawing()
        }
        return drawing
    }

    static func saveDrawing(_ drawing: PKDrawing, id: UUID) {
        try? drawing.dataRepresentation().write(to: fileURL("drawing.data", board: id), options: .atomic)
    }

    static func inkURL(_ layer: UUID, board: UUID) -> URL {
        fileURL("ink-" + layer.uuidString + ".data", board: board)
    }

    static func loadInk(_ layer: UUID, board: UUID) -> PKDrawing {
        guard let d = try? Data(contentsOf: inkURL(layer, board: board)),
              let drawing = try? PKDrawing(data: d) else {
            return PKDrawing()
        }
        return drawing
    }

    static func saveInk(_ drawing: PKDrawing, layer: UUID, board: UUID) {
        try? drawing.dataRepresentation().write(to: inkURL(layer, board: board), options: .atomic)
    }

    static func deleteInk(_ layer: UUID, board: UUID) {
        try? FileManager.default.removeItem(at: inkURL(layer, board: board))
    }

    /// ボードを丸ごと複製する
    static func copyBoard(from: UUID, to: UUID) -> Bool {
        let src = root.appendingPathComponent(from.uuidString, isDirectory: true)
        let dst = root.appendingPathComponent(to.uuidString, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
            return true
        } catch {
            return false
        }
    }

    static func deleteBoard(_ id: UUID) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString, isDirectory: true))
    }
}

// BEGIN-ARCHIVE
// ここから END-ARCHIVE までは Foundation だけで動く部分（ZIP と パワーポイント形式の組み立て）。
// 自動テストでは、この区間だけを取り出して単体で動かし、できたファイルを検証している

struct ArchiveFile {
    let name: String
    let data: Data
}

/// 無圧縮の ZIP を作る・読む。パワーポイント形式とボードファイルの入れ物に使う
enum ZipArchive {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for byte in raw {
                c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
            }
        }
        return c ^ 0xFFFFFFFF
    }

    private static func put16(_ v: Int, _ d: inout Data) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
    }

    private static func put32(_ v: UInt32, _ d: inout Data) {
        d.append(UInt8(v & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 24) & 0xFF))
    }

    static func make(_ files: [ArchiveFile]) -> Data {
        var out = Data()
        var central = Data()
        for f in files {
            let name = Data(f.name.utf8)
            let crc = crc32(f.data)
            let size = UInt32(f.data.count)
            let offset = UInt32(out.count)

            // 各ファイルの見出し
            put32(0x04034b50, &out)
            put16(20, &out)
            put16(0x0800, &out)
            put16(0, &out)
            put16(0, &out)
            put16(0x21, &out)
            put32(crc, &out)
            put32(size, &out)
            put32(size, &out)
            put16(name.count, &out)
            put16(0, &out)
            out.append(name)
            out.append(f.data)

            // 末尾に置く目次
            put32(0x02014b50, &central)
            put16(20, &central)
            put16(20, &central)
            put16(0x0800, &central)
            put16(0, &central)
            put16(0, &central)
            put16(0x21, &central)
            put32(crc, &central)
            put32(size, &central)
            put32(size, &central)
            put16(name.count, &central)
            put16(0, &central)
            put16(0, &central)
            put16(0, &central)
            put16(0, &central)
            put32(0, &central)
            put32(offset, &central)
            central.append(name)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        put32(0x06054b50, &out)
        put16(0, &out)
        put16(0, &out)
        put16(files.count, &out)
        put16(files.count, &out)
        put32(UInt32(central.count), &out)
        put32(centralOffset, &out)
        put16(0, &out)
        return out
    }

    /// このアプリが作った無圧縮の ZIP を読む。圧縮された ZIP は扱わない（nil を返す）
    static func read(_ data: Data) -> [ArchiveFile]? {
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> Int {
            Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
        }
        func u32(_ i: Int) -> Int {
            Int(bytes[i]) | (Int(bytes[i + 1]) << 8) | (Int(bytes[i + 2]) << 16) | (Int(bytes[i + 3]) << 24)
        }
        guard bytes.count >= 22 else { return nil }
        var eocd = -1
        var i = bytes.count - 22
        while i >= 0 {
            if u32(i) == 0x06054b50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        var result: [ArchiveFile] = []
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x02014b50 else { return nil }
            let method = u16(p + 10)
            let size = u32(p + 20)
            let nameLen = u16(p + 28)
            let extraLen = u16(p + 30)
            let commentLen = u16(p + 32)
            let local = u32(p + 42)
            guard method == 0, p + 46 + nameLen <= bytes.count else { return nil }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
            guard local + 30 <= bytes.count, u32(local) == 0x04034b50 else { return nil }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + size <= bytes.count else { return nil }
            if !name.hasSuffix("/") {
                result.append(ArchiveFile(name: name, data: Data(bytes[start..<(start + size)])))
            }
            p += 46 + nameLen + extraLen + commentLen
        }
        return result
    }
}

struct PPTXSlide {
    let jpeg: Data
    let width: Double
    let height: Double
}

/// 画像を1枚ずつスライドに貼ったパワーポイント形式（.pptx）を組み立てる
enum PPTXBuilder {
    static let slideW = 12192000
    static let slideH = 6858000
    static let xmlDecl = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    static let ns = "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\""
    static let relNS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let contentTypesHead = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="jpeg" ContentType="image/jpeg"/><Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/><Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/><Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/><Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>
"""
    static let rootRels = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/></Relationships>
"""
    static let master = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<p:sldMaster xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"><p:cSld><p:bg><p:bgRef idx="1001"><a:schemeClr val="bg1"/></p:bgRef></p:bg><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr></p:spTree></p:cSld><p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/><p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst></p:sldMaster>
"""
    static let masterRels = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/slideLayout1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme" Target="../theme/theme1.xml"/></Relationships>
"""
    static let layout = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<p:sldLayout xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" type="blank" preserve="1"><p:cSld name="Blank"><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>
"""
    static let layoutRels = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="../slideMasters/slideMaster1.xml"/></Relationships>
"""
    static let theme = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme"><a:themeElements><a:clrScheme name="Office"><a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1><a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1><a:dk2><a:srgbClr val="44546A"/></a:dk2><a:lt2><a:srgbClr val="E7E6E6"/></a:lt2><a:accent1><a:srgbClr val="4472C4"/></a:accent1><a:accent2><a:srgbClr val="ED7D31"/></a:accent2><a:accent3><a:srgbClr val="A5A5A5"/></a:accent3><a:accent4><a:srgbClr val="FFC000"/></a:accent4><a:accent5><a:srgbClr val="5B9BD5"/></a:accent5><a:accent6><a:srgbClr val="70AD47"/></a:accent6><a:hlink><a:srgbClr val="0563C1"/></a:hlink><a:folHlink><a:srgbClr val="954F72"/></a:folHlink></a:clrScheme><a:fontScheme name="Office"><a:majorFont><a:latin typeface="Calibri Light"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont><a:minorFont><a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont></a:fontScheme><a:fmtScheme name="Office"><a:fillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:fillStyleLst><a:lnStyleLst><a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln></a:lnStyleLst><a:effectStyleLst><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle></a:effectStyleLst><a:bgFillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>
"""

    private static func file(_ name: String, _ text: String) -> ArchiveFile {
        ArchiveFile(name: name, data: Data(text.utf8))
    }

    static func make(_ slides: [PPTXSlide]) -> Data {
        let n = slides.count
        var files: [ArchiveFile] = []

        var types = contentTypesHead
        for i in 1...max(1, n) where i <= n {
            types += "<Override PartName=\"/ppt/slides/slide\(i).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        types += "</Types>"
        files.append(file("[Content_Types].xml", types))
        files.append(file("_rels/.rels", rootRels))

        var pres = xmlDecl + "<p:presentation \(ns)><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst><p:sldIdLst>"
        for i in 1...max(1, n) where i <= n {
            pres += "<p:sldId id=\"\(255 + i)\" r:id=\"rId\(i + 1)\"/>"
        }
        pres += "</p:sldIdLst><p:sldSz cx=\"\(slideW)\" cy=\"\(slideH)\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>"
        files.append(file("ppt/presentation.xml", pres))

        var rels = xmlDecl + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(relNS)/slideMaster\" Target=\"slideMasters/slideMaster1.xml\"/>"
        for i in 1...max(1, n) where i <= n {
            rels += "<Relationship Id=\"rId\(i + 1)\" Type=\"\(relNS)/slide\" Target=\"slides/slide\(i).xml\"/>"
        }
        rels += "<Relationship Id=\"rId\(n + 2)\" Type=\"\(relNS)/theme\" Target=\"theme/theme1.xml\"/></Relationships>"
        files.append(file("ppt/_rels/presentation.xml.rels", rels))

        files.append(file("ppt/slideMasters/slideMaster1.xml", master))
        files.append(file("ppt/slideMasters/_rels/slideMaster1.xml.rels", masterRels))
        files.append(file("ppt/slideLayouts/slideLayout1.xml", layout))
        files.append(file("ppt/slideLayouts/_rels/slideLayout1.xml.rels", layoutRels))
        files.append(file("ppt/theme/theme1.xml", theme))

        for (index, slide) in slides.enumerated() {
            let i = index + 1
            // 縦横比を保って、スライドの中央にできるだけ大きく置く
            let w = max(1, slide.width)
            let h = max(1, slide.height)
            let s = min(Double(slideW) / w, Double(slideH) / h)
            let cx = Int(w * s)
            let cy = Int(h * s)
            let x = (slideW - cx) / 2
            let y = (slideH - cy) / 2

            let xml = xmlDecl + "<p:sld \(ns)><p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr><p:pic><p:nvPicPr><p:cNvPr id=\"2\" name=\"Board \(i)\"/><p:cNvPicPr><a:picLocks noChangeAspect=\"1\"/></p:cNvPicPr><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed=\"rId2\"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr><a:xfrm><a:off x=\"\(x)\" y=\"\(y)\"/><a:ext cx=\"\(cx)\" cy=\"\(cy)\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:pic></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>"
            files.append(file("ppt/slides/slide\(i).xml", xml))

            let srel = xmlDecl + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(relNS)/slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/><Relationship Id=\"rId2\" Type=\"\(relNS)/image\" Target=\"../media/image\(i).jpeg\"/></Relationships>"
            files.append(file("ppt/slides/_rels/slide\(i).xml.rels", srel))
            files.append(ArchiveFile(name: "ppt/media/image\(i).jpeg", data: slide.jpeg))
        }
        return ZipArchive.make(files)
    }
}
// END-ARCHIVE

/// ボード1枚を1つのファイル（.brainboard）にまとめる・取り出す
enum BoardPackage {
    static func pack(board: UUID, name: String) -> Data? {
        let dir = BoardStore.dir(board)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        var files: [ArchiveFile] = []
        let meta: [String: String] = ["name": name, "format": "1"]
        if let m = try? JSONEncoder().encode(meta) {
            files.append(ArchiveFile(name: "meta.json", data: m))
        }
        for n in names.sorted() where n != "meta.json" {
            let url = dir.appendingPathComponent(n)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            if let d = try? Data(contentsOf: url) {
                files.append(ArchiveFile(name: n, data: d))
            }
        }
        return ZipArchive.make(files)
    }

    /// 新しいボードとして取り出す。ボードファイルでなければ nil
    static func unpack(_ data: Data) -> BoardMeta? {
        guard let files = ZipArchive.read(data),
              files.contains(where: { $0.name == "board.json" }) else {
            return nil
        }
        let id = UUID()
        let dir = BoardStore.dir(id)
        var name = "読み込んだボード"
        for f in files {
            if f.name == "meta.json" {
                if let m = try? JSONDecoder().decode([String: String].self, from: f.data),
                   let n = m["name"], !n.isEmpty {
                    name = n
                }
                continue
            }
            // フォルダの外へ書き出すような名前は受け付けない
            if f.name.isEmpty || f.name.contains("/") || f.name.contains("..") {
                continue
            }
            try? f.data.write(to: dir.appendingPathComponent(f.name), options: .atomic)
        }
        return BoardMeta(id: id, name: name, modified: Date())
    }
}

// MARK: - PDF の読み込み置き場

final class PDFStore {
    static let shared = PDFStore()

    private var docs: [String: CGPDFDocument] = [:]
    private let lock = NSLock()

    func page(ref: String, board: UUID, index: Int) -> CGPDFPage? {
        lock.lock()
        defer { lock.unlock() }
        let key = board.uuidString + "/" + ref
        var doc = docs[key]
        if doc == nil {
            doc = CGPDFDocument(BoardStore.fileURL(ref, board: board) as CFURL)
            if let loaded = doc {
                docs[key] = loaded
            }
        }
        return doc?.page(at: index + 1)
    }

    private var rasters: [String: UIImage] = [:]

    /// 軽い表示やトリミング画面で使う、ページを画像にしたもの（1回作ったら使い回す）
    func raster(ref: String, board: UUID, index: Int) -> UIImage? {
        let key = board.uuidString + "/" + ref + "#\(index)"
        lock.lock()
        let cached = rasters[key]
        lock.unlock()
        if let cached = cached {
            return cached
        }
        guard let page = page(ref: ref, board: board, index: index) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let s = min(2400 / max(box.width, box.height), 4)
        let size = CGSize(width: max(1, box.width * s), height: max(1, box.height * s))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ItemRenderer.drawPDF(page, in: CGRect(origin: .zero, size: size), ctx: ctx.cgContext)
        }
        lock.lock()
        rasters[key] = image
        lock.unlock()
        return image
    }
}

// MARK: - 描画ルーチン（画面・拡大窓・書き出しで共通）

enum ItemRenderer {

    /// PDF の1ページを rect いっぱいに描く（座標は左上原点）
    static func drawPDF(_ page: CGPDFPage, in rect: CGRect, ctx: CGContext) {
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0, rect.width > 0, rect.height > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: rect.width / box.width, y: rect.height / box.height)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }

    static func normalizedCells(_ item: BoardItem) -> [String] {
        let n = max(1, item.rows) * max(1, item.cols)
        var c = item.cells
        if c.count < n {
            c.append(contentsOf: Array(repeating: "", count: n - c.count))
        }
        if c.count > n {
            c = Array(c.prefix(n))
        }
        return c
    }

    static func shapePath(_ kind: ShapeKind, in r: CGRect) -> UIBezierPath {
        let p = UIBezierPath()
        switch kind {
        case .rectangle:
            return UIBezierPath(rect: r)
        case .roundedRect:
            return UIBezierPath(roundedRect: r, cornerRadius: min(r.width, r.height) * 0.2)
        case .ellipse:
            return UIBezierPath(ovalIn: r)
        case .triangle:
            p.move(to: CGPoint(x: r.midX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            p.close()
        case .diamond:
            p.move(to: CGPoint(x: r.midX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.addLine(to: CGPoint(x: r.midX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.midY))
            p.close()
        case .star:
            let cx = r.midX
            let cy = r.midY
            let rx = r.width / 2
            let ry = r.height / 2
            for i in 0..<10 {
                let angle = -CGFloat.pi / 2 + CGFloat(i) * CGFloat.pi / 5
                let k: CGFloat = (i % 2 == 0) ? 1.0 : 0.42
                let pt = CGPoint(x: cx + cos(angle) * rx * k, y: cy + sin(angle) * ry * k)
                if i == 0 {
                    p.move(to: pt)
                } else {
                    p.addLine(to: pt)
                }
            }
            p.close()
        case .line:
            p.move(to: CGPoint(x: r.minX, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        case .arrow:
            let h = max(6, min(r.height / 2 - 2, 16))
            p.move(to: CGPoint(x: r.minX, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.move(to: CGPoint(x: r.maxX - h * 1.2, y: r.midY - h))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX - h * 1.2, y: r.midY + h))
        }
        return p
    }

    static func drawText(_ text: String, in rect: CGRect, size: CGFloat, color: UIColor, centered: Bool) {
        guard !text.isEmpty, rect.width > 1, rect.height > 1 else { return }
        let para = NSMutableParagraphStyle()
        para.alignment = centered ? .center : .left
        para.lineBreakMode = .byWordWrapping
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: size),
            .foregroundColor: color,
            .paragraphStyle: para
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        var target = rect
        if centered {
            let measured = str.boundingRect(
                with: CGSize(width: rect.width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
            let h = ceil(measured.height)
            if h < rect.height {
                target = CGRect(x: rect.minX, y: rect.minY + (rect.height - h) / 2, width: rect.width, height: h)
            }
        }
        str.draw(
            with: target,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
    }

    /// トリミング時に、元画像全体をどこに描けば rect に切り抜いた範囲が収まるか
    static func fullRect(for rect: CGRect, crop: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - crop.minX / crop.width * rect.width,
            y: rect.minY - crop.minY / crop.height * rect.height,
            width: rect.width / crop.width,
            height: rect.height / crop.height
        )
    }

    /// applyTransform が true のとき、回転と反転もここで掛ける（拡大窓・書き出し用）。
    /// 画面上の部品はビュー側で回転させるので false で呼ぶ
    static func draw(_ item: BoardItem, in rect: CGRect, image: UIImage?, board: UUID?, fastPDF: Bool = false, applyTransform: Bool = true) {
        guard applyTransform, item.isTransformed, let ctx = UIGraphicsGetCurrentContext() else {
            drawBody(item, in: rect, image: image, board: board, fastPDF: fastPDF)
            return
        }
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.concatenate(item.visualTransform)
        ctx.translateBy(x: -rect.midX, y: -rect.midY)
        drawBody(item, in: rect, image: image, board: board, fastPDF: fastPDF)
        ctx.restoreGState()
    }

    static func drawBody(_ item: BoardItem, in rect: CGRect, image: UIImage?, board: UUID?, fastPDF: Bool) {
        let color = UIColor(hex: item.colorHex)
        switch item.kind {
        case .text:
            if item.text.isEmpty {
                drawText("テキスト", in: rect.insetBy(dx: 6, dy: 4), size: item.fontSize, color: UIColor.lightGray, centered: false)
            } else {
                drawText(item.text, in: rect.insetBy(dx: 6, dy: 4), size: item.fontSize, color: color, centered: false)
            }

        case .sticky:
            let path = UIBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 4)
            color.setFill()
            path.fill()
            UIColor(white: 0, alpha: 0.12).setStroke()
            path.lineWidth = 1
            path.stroke()
            drawText(item.text, in: rect.insetBy(dx: 10, dy: 10), size: item.fontSize, color: color.contrastingText, centered: true)

        case .shape:
            let inner = rect.insetBy(dx: 3, dy: 3)
            let path = shapePath(item.shape, in: inner)
            if item.shape == .line || item.shape == .arrow {
                color.setStroke()
                path.lineWidth = 4
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            } else {
                color.setFill()
                path.fill()
                drawText(item.text, in: inner.insetBy(dx: 8, dy: 8), size: item.fontSize, color: color.contrastingText, centered: true)
            }

        case .image:
            if let image = image, image.size.width > 0, image.size.height > 0 {
                let ctx = UIGraphicsGetCurrentContext()
                ctx?.saveGState()
                ctx?.clip(to: rect)
                image.draw(in: fullRect(for: rect, crop: item.cropRect))
                ctx?.restoreGState()
            } else {
                UIColor(white: 0.9, alpha: 1).setFill()
                UIBezierPath(rect: rect).fill()
                drawText("画像", in: rect, size: 16, color: UIColor.gray, centered: true)
            }

        case .pdf:
            UIColor.white.setFill()
            UIBezierPath(rect: rect).fill()
            if let ref = item.fileRef, let board = board, let ctx = UIGraphicsGetCurrentContext() {
                let full = fullRect(for: rect, crop: item.cropRect)
                ctx.saveGState()
                ctx.clip(to: rect)
                if fastPDF, let raster = PDFStore.shared.raster(ref: ref, board: board, index: item.page ?? 0) {
                    // 動かしている間は画像で軽く描く
                    raster.draw(in: full)
                } else if let page = PDFStore.shared.page(ref: ref, board: board, index: item.page ?? 0) {
                    drawPDF(page, in: full, ctx: ctx)
                }
                ctx.restoreGState()
            } else {
                drawText("PDF", in: rect, size: 16, color: UIColor.gray, centered: true)
            }

        case .table:
            let rows = max(1, item.rows)
            let cols = max(1, item.cols)
            let cells = normalizedCells(item)
            UIColor.white.setFill()
            UIBezierPath(rect: rect).fill()
            let cw = rect.width / CGFloat(cols)
            let ch = rect.height / CGFloat(rows)
            for r in 0..<rows {
                for c in 0..<cols {
                    let cell = CGRect(x: rect.minX + CGFloat(c) * cw, y: rect.minY + CGFloat(r) * ch, width: cw, height: ch)
                    drawText(cells[r * cols + c], in: cell.insetBy(dx: 4, dy: 2), size: item.fontSize, color: color, centered: true)
                }
            }
            let lines = UIBezierPath()
            for r in 0...rows {
                let y = rect.minY + CGFloat(r) * ch
                lines.move(to: CGPoint(x: rect.minX, y: y))
                lines.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            for c in 0...cols {
                let x = rect.minX + CGFloat(c) * cw
                lines.move(to: CGPoint(x: x, y: rect.minY))
                lines.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            UIColor(white: 0.45, alpha: 1).setStroke()
            lines.lineWidth = 1
            lines.stroke()

        case .file:
            let path = UIBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 10)
            UIColor(white: 0.95, alpha: 1).setFill()
            path.fill()
            UIColor(white: 0.7, alpha: 1).setStroke()
            path.lineWidth = 1
            path.stroke()
            let iconSide = min(rect.height * 0.45, rect.width * 0.45)
            let iconRect = CGRect(x: rect.midX - iconSide / 2, y: rect.minY + rect.height * 0.12, width: iconSide, height: iconSide)
            if let icon = UIImage(systemName: "doc.fill")?.withTintColor(UIColor.systemBlue, renderingMode: .alwaysOriginal) {
                icon.draw(in: iconRect)
            }
            let nameRect = CGRect(x: rect.minX + 6, y: iconRect.maxY + 4, width: rect.width - 12, height: rect.maxY - iconRect.maxY - 8)
            drawText(item.displayName ?? "ファイル", in: nameRect, size: 13, color: UIColor.darkGray, centered: true)
        }
    }
}

enum BoardRenderer {

    static let gridSpacing: CGFloat = 40

    static func edgePoint(_ rect: CGRect, toward p: CGPoint) -> CGPoint {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let dx = p.x - c.x
        let dy = p.y - c.y
        if abs(dx) < 0.001 && abs(dy) < 0.001 {
            return c
        }
        let sx = abs(dx) < 0.001 ? CGFloat.greatestFiniteMagnitude : (rect.width / 2) / abs(dx)
        let sy = abs(dy) < 0.001 ? CGFloat.greatestFiniteMagnitude : (rect.height / 2) / abs(dy)
        let s = min(sx, sy, 1)
        return CGPoint(x: c.x + dx * s, y: c.y + dy * s)
    }

    static func connectorPath(_ data: BoardData) -> UIBezierPath {
        let path = UIBezierPath()
        for con in data.connectors {
            guard let a = data.items.first(where: { $0.id == con.from }),
                  let b = data.items.first(where: { $0.id == con.to }) else {
                continue
            }
            // 隠したレイヤーの部品につながる線は描かない
            if !data.isLayerVisible(data.layerID(of: a)) || !data.isLayerVisible(data.layerID(of: b)) {
                continue
            }
            let ca = CGPoint(x: a.frame.midX, y: a.frame.midY)
            let cb = CGPoint(x: b.frame.midX, y: b.frame.midY)
            path.move(to: edgePoint(a.frame, toward: cb))
            path.addLine(to: edgePoint(b.frame, toward: ca))
        }
        return path
    }

    static func drawGrid(in rect: CGRect) {
        let sp = gridSpacing
        let countX = rect.width / sp
        let countY = rect.height / sp
        guard countX * countY < 40000 else { return }
        UIColor(white: 0.78, alpha: 1).setFill()
        var y = floor((rect.minY - sp / 2) / sp) * sp + sp / 2
        while y <= rect.maxY {
            var x = floor((rect.minX - sp / 2) / sp) * sp + sp / 2
            while x <= rect.maxX {
                UIBezierPath(ovalIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)).fill()
                x += sp
            }
            y += sp
        }
    }

    static func inkImage(_ drawing: PKDrawing, rect: CGRect, scale: CGFloat) -> UIImage? {
        guard !drawing.strokes.isEmpty, rect.width > 0, rect.height > 0 else { return nil }
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: rect, scale: scale)
        }
        return ink
    }

    /// 呼び出し側で「原稿の座標 = 描画先の座標」になるよう変換済みであること
    /// 表示中のレイヤーの手書きを、レイヤーごとの画像にする
    static func inkImages(_ drawings: [UUID: PKDrawing], data: BoardData, rect: CGRect, scale: CGFloat) -> [UUID: UIImage] {
        var result: [UUID: UIImage] = [:]
        for (id, drawing) in drawings where data.isLayerVisible(id) {
            if let image = inkImage(drawing, rect: rect, scale: scale) {
                result[id] = image
            }
        }
        return result
    }

    private static func drawItem(_ item: BoardItem, images: [String: UIImage], board: UUID?, fastPDF: Bool) {
        var img: UIImage?
        if let ref = item.fileRef {
            img = images[ref]
        }
        ItemRenderer.draw(item, in: item.frame, image: img, board: board, fastPDF: fastPDF)
    }

    /// 下のレイヤーから順に「部品 → 手書き」を重ねて描く
    static func drawContent(in rect: CGRect, inks: [UUID: UIImage], data: BoardData, images: [String: UIImage], board: UUID?, fastPDF: Bool) {
        if data.showGrid {
            drawGrid(in: rect)
        }
        let cons = connectorPath(data)
        UIColor(white: 0.4, alpha: 1).setStroke()
        cons.lineWidth = 2
        cons.stroke()

        let layers = data.layerList
        if layers.isEmpty {
            for item in data.items where item.visualBounds.intersects(rect) {
                drawItem(item, images: images, board: board, fastPDF: fastPDF)
            }
            for (_, ink) in inks {
                ink.draw(in: rect)
            }
            return
        }
        for layer in layers where layer.visible {
            for item in data.items where data.layerID(of: item) == layer.id && item.visualBounds.intersects(rect) {
                drawItem(item, images: images, board: board, fastPDF: fastPDF)
            }
            inks[layer.id]?.draw(in: rect)
        }
    }

    static func image(rect: CGRect, scale: CGFloat, drawings: [UUID: PKDrawing], data: BoardData, images: [String: UIImage], board: UUID?, fastPDF: Bool = false) -> UIImage {
        let inks = inkImages(drawings, data: data, rect: rect, scale: scale)
        let size = CGSize(width: max(1, rect.width * scale), height: max(1, rect.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let c = ctx.cgContext
            c.scaleBy(x: scale, y: scale)
            c.translateBy(x: -rect.minX, y: -rect.minY)
            drawContent(in: rect, inks: inks, data: data, images: images, board: board, fastPDF: fastPDF)
        }
    }

    static func pdf(rect: CGRect, drawings: [UUID: PKDrawing], data: BoardData, images: [String: UIImage], board: UUID?) -> Data {
        let inks = inkImages(drawings, data: data, rect: rect, scale: 3)
        let page = CGRect(origin: .zero, size: rect.size)
        let renderer = UIGraphicsPDFRenderer(bounds: page)
        return renderer.pdfData { ctx in
            ctx.beginPage()
            let c = ctx.cgContext
            c.translateBy(x: -rect.minX, y: -rect.minY)
            drawContent(in: rect, inks: inks, data: data, images: images, board: board, fastPDF: false)
        }
    }
}

// MARK: - 画面全体で共有する状態

final class BoardModel: ObservableObject {
    // 画面 → 本体
    @Published var isViewing = false
    @Published var penOn = true
    @Published var loupeVisible = true
    @Published var magnification: Double = 2.0
    @Published var showGrid = true
    @Published var connectMode = false

    // 本体 → 画面
    @Published var boardName = ""
    @Published var boards: [BoardMeta] = []
    @Published var currentBoardID: UUID? = nil
    @Published var zoomPercent = 100
    @Published var scenes: [BoardScene] = []
    @Published var selectedKind: ItemKind? = nil
    @Published var selectedLocked = false
    @Published var selectedFreeAspect = false
    @Published var layers: [BoardLayer] = []
    @Published var activeLayerID: UUID? = nil
    @Published var hint: String? = nil

    weak var controller: BoardViewController?
}

// MARK: - SwiftUI 側（四隅と上部のメニュー）

extension View {
    func barStyle() -> some View {
        self
            .padding(6)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct IconLabel: View {
    let symbol: String
    var active: Bool = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18))
            .frame(width: 36, height: 36)
            .foregroundColor(active ? Color.white : Color.primary)
            .background(active ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

struct IconButton: View {
    let symbol: String
    var active: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconLabel(symbol: symbol, active: active)
        }
    }
}

struct ContentView: View {
    @StateObject private var model = BoardModel()
    @State private var showBoards = false
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showLayers = false

    private var activeLayerName: String {
        model.layers.first(where: { $0.id == model.activeLayerID })?.name ?? "レイヤー"
    }

    var body: some View {
        ZStack {
            BoardView(model: model)
                .ignoresSafeArea()

            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    topLeft
                    Spacer(minLength: 0)
                    topCenter
                    Spacer(minLength: 0)
                    topRight
                }
                if !model.isViewing,
                   let kind = model.selectedKind,
                   kind != .image, kind != .pdf, kind != .file {
                    SelectionBar(model: model)
                }
                if let hint = model.hint {
                    Text(hint)
                        .font(.footnote)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 8) {
                    bottomLeft
                    Spacer(minLength: 0)
                    bottomRight
                }
            }
            .padding(10)
        }
        .sheet(isPresented: $showBoards) {
            BoardListView(model: model, isPresented: $showBoards)
        }
        .sheet(isPresented: $showLayers) {
            LayerListView(model: model, isPresented: $showLayers)
        }
        .alert("ボード名を変更", isPresented: $showRename) {
            TextField("名前", text: $renameText)
            Button("変更") {
                model.controller?.renameBoard(renameText)
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    // 左上：ボード一覧へ戻る・ボード名
    private var topLeft: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "chevron.left") {
                showBoards = true
            }
            Button {
                renameText = model.boardName
                showRename = true
            } label: {
                Text(model.boardName.isEmpty ? "ボード" : model.boardName)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: 180)
                    .foregroundColor(.primary)
            }
            .padding(.trailing, 6)
        }
        .barStyle()
    }

    // 上中央：モード切替と挿入ツール
    private var topCenter: some View {
        HStack(spacing: 4) {
            Picker("モード", selection: $model.isViewing) {
                Text("描画").tag(false)
                Text("閲覧").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 130)

            if model.isViewing {
                Toggle("拡大窓", isOn: $model.loupeVisible)
                    .fixedSize()
                    .padding(.leading, 8)
                if model.loupeVisible {
                    Slider(value: $model.magnification, in: 1...5, step: 0.1)
                        .frame(width: 150)
                    Text(String(format: "×%.1f", model.magnification))
                        .monospacedDigit()
                        .frame(width: 48)
                }
            } else {
                IconButton(symbol: "pencil.tip.crop.circle", active: model.penOn) {
                    model.penOn.toggle()
                }
                IconButton(symbol: "character.textbox") {
                    model.controller?.addText()
                }
                Menu {
                    ForEach(ShapeKind.allCases, id: \.self) { kind in
                        Button {
                            model.controller?.addShape(kind)
                        } label: {
                            Label(kind.label, systemImage: kind.symbol)
                        }
                    }
                } label: {
                    IconLabel(symbol: "square.on.circle")
                }
                IconButton(symbol: "note.text") {
                    model.controller?.addSticky()
                }
                IconButton(symbol: "tablecells") {
                    model.controller?.addTable()
                }
                Menu {
                    Button {
                        model.controller?.pickPhoto()
                    } label: {
                        Label("写真を選ぶ", systemImage: "photo")
                    }
                    Button {
                        model.controller?.pickFile()
                    } label: {
                        Label("ファイルを読み込む（PDF・画像など）", systemImage: "folder")
                    }
                    Button {
                        model.controller?.pasteClipboard()
                    } label: {
                        Label("貼り付け", systemImage: "doc.on.clipboard")
                    }
                } label: {
                    IconLabel(symbol: "paperclip")
                }
            }
        }
        .barStyle()
    }

    // 右上：一覧・取り消し・書き出し・ファイル・新規
    private var topRight: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "square.stack") {
                showBoards = true
            }
            IconButton(symbol: "arrow.uturn.backward") {
                model.controller?.undo()
            }
            IconButton(symbol: "arrow.uturn.forward") {
                model.controller?.redo()
            }
            Menu {
                Button {
                    model.controller?.export(.png)
                } label: {
                    Label("画像（PNG）", systemImage: "photo")
                }
                Button {
                    model.controller?.export(.jpeg)
                } label: {
                    Label("画像（JPEG）", systemImage: "photo")
                }
                Button {
                    model.controller?.export(.pdf)
                } label: {
                    Label("PDF", systemImage: "doc.richtext")
                }
                Button {
                    model.controller?.export(.pptx)
                } label: {
                    Label("パワーポイント（1シーン＝1スライド）", systemImage: "rectangle.on.rectangle")
                }
                Divider()
                Button {
                    model.controller?.export(.boardFile)
                } label: {
                    Label("ボードファイル（保管・受け渡し用）", systemImage: "archivebox")
                }
            } label: {
                IconLabel(symbol: "square.and.arrow.up")
            }
            Menu {
                Button("新規ボード") {
                    model.controller?.newBoard()
                }
                Button("ボードを開く") {
                    showBoards = true
                }
                Button("複製して開く（名前を付けて保存）") {
                    model.controller?.duplicateCurrentBoard()
                }
                Button("名前を変更") {
                    renameText = model.boardName
                    showRename = true
                }
                Button("ボードファイルを読み込む") {
                    model.controller?.importBoardFile()
                }
                Divider()
                Button("貼り付け") {
                    model.controller?.pasteClipboard()
                }
                Button("全体を表示") {
                    model.controller?.zoomToFit()
                }
                Button(model.showGrid ? "ドット方眼を隠す" : "ドット方眼を表示") {
                    model.showGrid.toggle()
                }
            } label: {
                IconLabel(symbol: "ellipsis")
            }
            IconButton(symbol: "square.and.pencil") {
                model.controller?.newBoard()
            }
        }
        .barStyle()
    }

    // 左下：拡大率とシーン
    private var bottomLeft: some View {
        HStack(spacing: 4) {
            Menu {
                Button("10%") { model.controller?.setZoomPercent(10) }
                Button("25%") { model.controller?.setZoomPercent(25) }
                Button("50%") { model.controller?.setZoomPercent(50) }
                Button("100%") { model.controller?.setZoomPercent(100) }
                Button("150%") { model.controller?.setZoomPercent(150) }
                Button("200%") { model.controller?.setZoomPercent(200) }
                Button("400%") { model.controller?.setZoomPercent(400) }
                Divider()
                Button("全体を表示") { model.controller?.zoomToFit() }
            } label: {
                Text("\(model.zoomPercent)%")
                    .monospacedDigit()
                    .frame(width: 58, height: 36)
                    .foregroundColor(.primary)
            }
            Divider().frame(height: 24)
            IconButton(symbol: "chevron.left") {
                model.controller?.stepScene(-1)
            }
            Menu {
                if model.scenes.isEmpty {
                    Text("シーンはまだありません")
                }
                ForEach(model.scenes) { scene in
                    Button(scene.name) {
                        model.controller?.goScene(scene.id)
                    }
                }
                Divider()
                Button {
                    model.controller?.addScene()
                } label: {
                    Label("今の表示をシーンに追加", systemImage: "plus")
                }
                if !model.scenes.isEmpty {
                    Menu("シーンを削除") {
                        ForEach(model.scenes) { scene in
                            Button(scene.name, role: .destructive) {
                                model.controller?.deleteScene(scene.id)
                            }
                        }
                    }
                }
            } label: {
                IconLabel(symbol: "list.bullet")
            }
            IconButton(symbol: "chevron.right") {
                model.controller?.stepScene(1)
            }
            Divider().frame(height: 24)
            IconButton(symbol: "star.square") {
                model.controller?.addScene()
            }
        }
        .barStyle()
    }

    // 右下：コネクタ・ドット方眼
    private var bottomRight: some View {
        HStack(spacing: 4) {
            // 作業レイヤーの名前。タップでレイヤー一覧を開く
            Button {
                showLayers = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.3.layers.3d")
                        .font(.system(size: 18))
                    Text(activeLayerName)
                        .font(.subheadline)
                        .lineLimit(1)
                        .frame(maxWidth: 120)
                }
                .frame(height: 36)
                .padding(.horizontal, 8)
                .foregroundColor(.primary)
            }
            Divider().frame(height: 24)
            if !model.isViewing {
                IconButton(symbol: "point.3.connected.trianglepath.dotted", active: model.connectMode) {
                    model.connectMode.toggle()
                }
            }
            IconButton(symbol: "square.grid.3x3", active: model.showGrid) {
                model.showGrid.toggle()
            }
        }
        .barStyle()
    }
}

/// 文字や色を持つ部品を選んだときに出る操作バー。
/// 重なり・変形・編集・削除などは、部品の長押しメニューにある
struct SelectionBar: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        HStack(spacing: 14) {
            if model.selectedKind == .text || model.selectedKind == .sticky || model.selectedKind == .shape {
                Button("文字を編集") {
                    model.controller?.editSelectionText()
                }
            }
            if model.selectedKind == .table {
                Menu("表") {
                    Button("行を追加") { model.controller?.tableOp(rowDelta: 1, colDelta: 0) }
                    Button("行を削除") { model.controller?.tableOp(rowDelta: -1, colDelta: 0) }
                    Button("列を追加") { model.controller?.tableOp(rowDelta: 0, colDelta: 1) }
                    Button("列を削除") { model.controller?.tableOp(rowDelta: 0, colDelta: -1) }
                }
            }
            Menu("色") {
                ForEach(boardPalette) { c in
                    Button(c.name) {
                        model.controller?.setSelectionColor(c.hex)
                    }
                }
            }
            Button("A−") {
                model.controller?.changeFontSize(-4)
            }
            Button("A＋") {
                model.controller?.changeFontSize(4)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

struct BoardListView: View {
    @ObservedObject var model: BoardModel
    @Binding var isPresented: Bool
    @State private var renameTarget: UUID?
    @State private var renameText = ""
    @State private var showRename = false
    @State private var deleteTarget: BoardMeta?
    @State private var showDelete = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    /// 新しく触ったボードが上
    private var sorted: [BoardMeta] {
        model.boards.sorted { $0.modified > $1.modified }
    }

    var body: some View {
        NavigationView {
            List {
                Section(footer: Text("描いた内容は自動で保存されます。右上の共有ボタンから、ボードファイルとして書き出して保管できます。")) {
                    ForEach(sorted) { board in
                        HStack(spacing: 12) {
                            Button {
                                model.controller?.openBoard(board.id)
                                isPresented = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(board.name)
                                            .foregroundColor(.primary)
                                        Text(BoardListView.dateFormatter.string(from: board.modified))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if board.id == model.currentBoardID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)

                            Menu {
                                Button("開く") {
                                    model.controller?.openBoard(board.id)
                                    isPresented = false
                                }
                                Button("複製") {
                                    model.controller?.duplicateBoard(board.id, open: false)
                                }
                                Button("名前を変更") {
                                    renameTarget = board.id
                                    renameText = board.name
                                    showRename = true
                                }
                                Button("削除", role: .destructive) {
                                    deleteTarget = board
                                    showDelete = true
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(width: 30, height: 30)
                            }
                        }
                    }
                }
            }
            .navigationTitle("ボード一覧")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("閉じる") {
                        isPresented = false
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button("読み込む") {
                        model.controller?.importBoardFile()
                    }
                    Button("新規ボード") {
                        model.controller?.newBoard()
                        isPresented = false
                    }
                }
            }
            .alert("ボード名を変更", isPresented: $showRename) {
                TextField("名前", text: $renameText)
                Button("変更") {
                    if let id = renameTarget {
                        model.controller?.renameBoard(id: id, name: renameText)
                    }
                }
                Button("キャンセル", role: .cancel) {}
            }
            .alert("ボードを削除しますか？", isPresented: $showDelete) {
                Button("削除", role: .destructive) {
                    if let board = deleteTarget {
                        model.controller?.deleteBoard(board.id)
                    }
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("「\(deleteTarget?.name ?? "")」を削除します。この操作は取り消せません。")
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// レイヤー一覧。上にあるものほど手前に表示される
struct LayerListView: View {
    @ObservedObject var model: BoardModel
    @Binding var isPresented: Bool
    @State private var editMode = EditMode.inactive
    @State private var renameTarget: UUID?
    @State private var renameText = ""
    @State private var showRename = false
    @State private var deleteTarget: BoardLayer?
    @State private var showDelete = false

    private var shown: [BoardLayer] {
        Array(model.layers.reversed())
    }

    var body: some View {
        NavigationView {
            List {
                Section(footer: Text("上にあるレイヤーほど手前に表示されます。チェックの付いたレイヤーが、いま描き込むレイヤーです。部品をタップすると、その部品のレイヤーに自動で切り替わります。")) {
                    ForEach(shown) { layer in
                        HStack(spacing: 12) {
                            Button {
                                model.controller?.toggleLayerVisible(layer.id)
                            } label: {
                                Image(systemName: layer.visible ? "eye" : "eye.slash")
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.borderless)

                            Button {
                                model.controller?.setActiveLayer(layer.id)
                            } label: {
                                HStack {
                                    Text(layer.name)
                                        .foregroundColor(layer.visible ? Color.primary : Color.secondary)
                                    Spacer()
                                    if layer.id == model.activeLayerID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)

                            Menu {
                                Button("名前を変更") {
                                    renameTarget = layer.id
                                    renameText = layer.name
                                    showRename = true
                                }
                                Button("削除", role: .destructive) {
                                    deleteTarget = layer
                                    showDelete = true
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(width: 30, height: 30)
                            }
                        }
                    }
                    .onMove { from, to in
                        var list = shown
                        list.move(fromOffsets: from, toOffset: to)
                        model.controller?.setLayerOrder(list.reversed().map { $0.id })
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("レイヤー")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("閉じる") {
                        isPresented = false
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button(editMode == .active ? "完了" : "並べ替え") {
                        editMode = (editMode == .active) ? .inactive : .active
                    }
                    Button("追加") {
                        model.controller?.addLayer()
                    }
                }
            }
            .alert("レイヤー名を変更", isPresented: $showRename) {
                TextField("名前", text: $renameText)
                Button("変更") {
                    if let id = renameTarget {
                        model.controller?.renameLayer(id, name: renameText)
                    }
                }
                Button("キャンセル", role: .cancel) {}
            }
            .alert("レイヤーを削除しますか？", isPresented: $showDelete) {
                Button("削除", role: .destructive) {
                    if let layer = deleteTarget {
                        model.controller?.deleteLayer(layer.id)
                    }
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("「\(deleteTarget?.name ?? "")」の手書きと部品がすべて消えます。この操作は取り消せません。")
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct BoardView: UIViewControllerRepresentable {
    let model: BoardModel

    func makeUIViewController(context: Context) -> BoardViewController {
        let vc = BoardViewController(model: model)
        model.controller = vc
        return vc
    }

    func updateUIViewController(_ uiViewController: BoardViewController, context: Context) {}
}

// MARK: - 部品ビュー

/// テキスト・図形・付箋・表などを1つ表示するビュー
final class ItemView: UIView {
    var item: BoardItem {
        didSet { setNeedsDisplay() }
    }
    var imageProvider: ((String) -> UIImage?)?
    var boardID: UUID?

    init(item: BoardItem) {
        self.item = item
        super.init(frame: item.frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    override func draw(_ rect: CGRect) {
        var img: UIImage?
        if let ref = item.fileRef {
            img = imageProvider?(ref)
        }
        ItemRenderer.draw(item, in: bounds, image: img, board: boardID, fastPDF: false, applyTransform: false)
    }

    /// 拡大してもぼやけないよう、表示倍率に合わせて描き直す
    func updateScale(zoom: CGFloat, screenScale: CGFloat) {
        let desired = screenScale * max(1, zoom)
        let area = max(1, bounds.width * bounds.height)
        let cap = sqrt(4_000_000 / area)
        let s = max(1, min(desired, cap))
        if abs(contentScaleFactor - s) > 0.01 {
            contentScaleFactor = s
            setNeedsDisplay()
        }
    }
}

/// PDF の1ページを表示するビュー。タイル描画なので、大きなPDFでも拡大してくっきり見える
final class PDFTileView: UIView {
    private let pdfRef: String?
    private let pdfPage: Int
    private let pdfBoard: UUID?
    private let lock = NSLock()
    private var cropValue = CGRect(x: 0, y: 0, width: 1, height: 1)

    override class var layerClass: AnyClass {
        CATiledLayer.self
    }

    init(frame: CGRect, ref: String?, page: Int, board: UUID?) {
        self.pdfRef = ref
        self.pdfPage = page
        self.pdfBoard = board
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .white
        contentMode = .redraw
        if let tiled = layer as? CATiledLayer {
            tiled.levelsOfDetail = 8
            tiled.levelsOfDetailBias = 5
            tiled.tileSize = CGSize(width: 512, height: 512)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    func setCrop(_ crop: CGRect) {
        lock.lock()
        let changed = (cropValue != crop)
        cropValue = crop
        lock.unlock()
        if changed {
            layer.setNeedsDisplay()
        }
    }

    override func draw(_ layer: CALayer, in ctx: CGContext) {
        let area = layer.bounds
        lock.lock()
        let crop = cropValue
        lock.unlock()
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(area)
        guard let ref = pdfRef,
              let board = pdfBoard,
              let page = PDFStore.shared.page(ref: ref, board: board, index: pdfPage) else {
            return
        }
        ctx.saveGState()
        ctx.clip(to: area)
        ItemRenderer.drawPDF(page, in: ItemRenderer.fullRect(for: area, crop: crop), ctx: ctx)
        ctx.restoreGState()
    }
}

extension UIResponder {
    private static weak var capturedResponder: UIResponder?

    /// いま入力を受けている部品を返す。
    /// 投げ縄で囲んだ手書きのコピーや削除は、この部品に頼むと実行できる
    static func currentFirstResponder() -> UIResponder? {
        capturedResponder = nil
        UIApplication.shared.sendAction(#selector(UIResponder.boardCaptureResponder(_:)), to: nil, from: nil, for: nil)
        return capturedResponder
    }

    @objc private func boardCaptureResponder(_ sender: Any?) {
        UIResponder.capturedResponder = self
    }
}

/// ペン部品が持つ標準メニューのうち「Select All」「Insert Space」を出さないようにしたキャンバス
final class BoardCanvasView: PKCanvasView {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let name = NSStringFromSelector(action).lowercased()
        if name.hasPrefix("selectall") || name.contains("insertspace") {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }
}

/// 作業レイヤー以外の手書きを表示するビュー（表示専用）。
/// タイル描画なので、拡大してもくっきり見える
final class InkTileView: UIView {
    private static let renderLock = NSLock()
    private let lock = NSLock()
    private var drawing = PKDrawing()
    private var origin = CGPoint.zero

    override class var layerClass: AnyClass {
        CATiledLayer.self
    }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        if let tiled = layer as? CATiledLayer {
            tiled.levelsOfDetail = 8
            tiled.levelsOfDetailBias = 3
            tiled.tileSize = CGSize(width: 512, height: 512)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    /// 手書きを差し替える。ビューは手書きのある範囲だけを覆う
    func setDrawing(_ newDrawing: PKDrawing) {
        let b = newDrawing.bounds
        let valid = !newDrawing.strokes.isEmpty && !b.isNull && !b.isInfinite && !b.isEmpty
        let area = valid ? b.insetBy(dx: -40, dy: -40).integral : CGRect.zero
        lock.lock()
        drawing = newDrawing
        origin = area.origin
        lock.unlock()
        transform = .identity
        frame = area
        layer.setNeedsDisplay()
    }

    override func draw(_ layer: CALayer, in ctx: CGContext) {
        lock.lock()
        let current = drawing
        let o = origin
        lock.unlock()
        guard !current.strokes.isEmpty else { return }
        let box = ctx.boundingBoxOfClipPath
        guard box.width > 0, box.height > 0 else { return }
        let scale = min(max(abs(ctx.ctm.a), 0.05), 8)
        let rect = box.offsetBy(dx: o.x, dy: o.y)

        var image: UIImage?
        InkTileView.renderLock.lock()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = current.image(from: rect, scale: scale)
        }
        InkTileView.renderLock.unlock()

        guard let tile = image else { return }
        UIGraphicsPushContext(ctx)
        tile.draw(in: box)
        UIGraphicsPopContext()
    }
}

/// 写真やPDFのトリミング画面
final class CropController: UIViewController {
    private let image: UIImage
    private var unit: CGRect
    private var startUnit = CGRect.zero
    private let imageView = UIImageView()
    private let box = UIView()
    private var handles: [UIView] = []
    var onDone: ((CGRect) -> Void)?

    init(image: UIImage, crop: CGRect) {
        self.image = image
        self.unit = crop
        super.init(nibName: nil, bundle: nil)
        self.title = "トリミング"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.12, alpha: 1)

        imageView.image = image
        imageView.contentMode = .scaleToFill
        view.addSubview(imageView)

        box.layer.borderColor = UIColor.systemYellow.cgColor
        box.layer.borderWidth = 2
        box.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.10)
        view.addSubview(box)
        box.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(moveBox(_:))))

        for i in 0..<4 {
            let h = UIView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
            h.backgroundColor = UIColor.systemYellow
            h.layer.cornerRadius = 20
            h.layer.borderColor = UIColor.white.cgColor
            h.layer.borderWidth = 2
            h.tag = i
            h.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(resizeBox(_:))))
            view.addSubview(h)
            handles.append(h)
        }

        navigationItem.leftBarButtonItems = [
            UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped)),
            UIBarButtonItem(title: "全体に戻す", style: .plain, target: self, action: #selector(resetTapped))
        ]
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(doneTapped)
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let area = view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 30, dy: 30)
        guard area.width > 0, area.height > 0, image.size.width > 0, image.size.height > 0 else { return }
        let s = min(area.width / image.size.width, area.height / image.size.height)
        let w = image.size.width * s
        let h = image.size.height * s
        imageView.frame = CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        layoutBox()
    }

    private func layoutBox() {
        let f = imageView.frame
        let r = CGRect(
            x: f.minX + unit.minX * f.width,
            y: f.minY + unit.minY * f.height,
            width: unit.width * f.width,
            height: unit.height * f.height
        )
        box.frame = r
        let corners = [
            CGPoint(x: r.minX, y: r.minY),
            CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.minX, y: r.maxY),
            CGPoint(x: r.maxX, y: r.maxY)
        ]
        for (i, h) in handles.enumerated() {
            h.center = corners[i]
        }
    }

    @objc private func moveBox(_ g: UIPanGestureRecognizer) {
        let f = imageView.frame
        guard f.width > 0, f.height > 0 else { return }
        if g.state == .began {
            startUnit = unit
        }
        let t = g.translation(in: view)
        var u = startUnit
        u.origin.x = min(max(startUnit.minX + t.x / f.width, 0), 1 - u.width)
        u.origin.y = min(max(startUnit.minY + t.y / f.height, 0), 1 - u.height)
        unit = u
        layoutBox()
    }

    @objc private func resizeBox(_ g: UIPanGestureRecognizer) {
        let f = imageView.frame
        guard f.width > 0, f.height > 0, let tag = g.view?.tag else { return }
        if g.state == .began {
            startUnit = unit
        }
        let t = g.translation(in: view)
        let dx = t.x / f.width
        let dy = t.y / f.height
        let minSide: CGFloat = 0.05
        var x0 = startUnit.minX
        var y0 = startUnit.minY
        var x1 = startUnit.maxX
        var y1 = startUnit.maxY
        if tag == 0 || tag == 2 {
            x0 = min(max(x0 + dx, 0), x1 - minSide)
        } else {
            x1 = max(min(x1 + dx, 1), x0 + minSide)
        }
        if tag == 0 || tag == 1 {
            y0 = min(max(y0 + dy, 0), y1 - minSide)
        } else {
            y1 = max(min(y1 + dy, 1), y0 + minSide)
        }
        unit = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        layoutBox()
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func resetTapped() {
        unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        layoutBox()
    }

    @objc private func doneTapped() {
        let result = unit
        dismiss(animated: true)
        onDone?(result)
    }
}

/// 文字入力用の小さな画面
final class TextEditController: UIViewController {
    private let textView = UITextView()
    private let initialText: String
    var onDone: ((String) -> Void)?

    init(title: String, text: String) {
        self.initialText = text
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        textView.frame = view.bounds.insetBy(dx: 12, dy: 12)
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.font = UIFont.systemFont(ofSize: 20)
        textView.text = initialText
        view.addSubview(textView)
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(doneTapped)
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        textView.becomeFirstResponder()
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
    }

    @objc private func doneTapped() {
        let text = textView.text ?? ""
        dismiss(animated: true)
        onDone?(text)
    }
}

// MARK: - キャンバス本体

final class BoardViewController: UIViewController,
    PKCanvasViewDelegate,
    UIGestureRecognizerDelegate,
    PHPickerViewControllerDelegate,
    UIDocumentPickerDelegate,
    QLPreviewControllerDataSource,
    UIEditMenuInteractionDelegate {

    private enum DragMode {
        case none, move, resize, rotate
    }

    private enum PickerPurpose {
        case attach, boardFile
    }

    enum ExportKind {
        case png, jpeg, pdf, pptx, boardFile
    }

    private var pickerPurpose = PickerPurpose.attach

    enum ZOrderOp {
        case front, forward, backward, back
    }

    // コピーした部品の置き場（ボードをまたいで貼れるよう、アプリ全体で1つ）
    private static var clipboardItems: [BoardItem] = []
    private static var clipboardBoard: UUID?

    private let model: BoardModel
    private let canvasView = BoardCanvasView()
    private let toolPicker = PKToolPicker()
    private let loupe = LoupeView()

    // 原稿の下敷き（方眼・コネクタ・部品）。PencilKit の線の下に置く
    private let contentView = UIView()
    private let gridView = UIView()
    private let connectorLayer = CAShapeLayer()
    private let selectionView = UIView()
    private var handleViews: [UIView] = []
    private let rotateHandleView = UIView()
    private var itemViews: [UUID: ItemView] = [:]
    private var pdfViews: [UUID: PDFTileView] = [:]
    private var inkViews: [UUID: InkTileView] = [:]

    // 作業レイヤーより上のレイヤーを載せる板。PencilKit の線よりも手前に置く
    private let topView = UIView()
    // レイヤーごとの手書き。作業レイヤーの分は canvasView が最新を持つ
    private var drawings: [UUID: PKDrawing] = [:]
    private let fallbackLayerID = UUID()

    private var tap: UITapGestureRecognizer!
    private var itemPan: UIPanGestureRecognizer!

    private var data = BoardData()
    private var boards: [BoardMeta] = []
    private var boardID: UUID?
    private var images: [String: UIImage] = [:]

    private var selectedID: UUID?
    private var connectFrom: UUID?
    private var dragMode = DragMode.none
    private var dragStartFrame = CGRect.zero
    private var dragStartRotation: CGFloat = 0
    private var dragCorner = 3
    private var objectLongPress: UILongPressGestureRecognizer!
    private var objectMenuInteraction: UIEditMenuInteraction!
    private var menuItemID: UUID?
    private var inkMenuElements: [UIMenuElement] = []
    private var didShowMenuHint = false
    private var dragBefore: BoardData?
    private var sceneIndex = -1
    private var previewURL: URL?

    private var cancellables = Set<AnyCancellable>()
    private let renderQueue = DispatchQueue(label: "board.loupe.render", qos: .userInteractive)
    private var magnification: CGFloat = 2.0
    private var isRendering = false
    private var needsRender = false
    private let fineQueue = DispatchQueue(label: "board.loupe.fine", qos: .userInitiated)
    private var loupeGeneration = 0
    private var fineWorkItem: DispatchWorkItem?
    private var didInitialLayout = false
    private var pendingCenter = false
    private var saveWorkItem: DispatchWorkItem?
    private var hintWorkItem: DispatchWorkItem?
    private var originalPanTouchTypes: [NSNumber] = []
    private var lastViewing: Bool?
    private var lastPen: Bool?

    /// 原稿の広さ（ポイント）。開始位置は中央なので、上下左右に約2万ずつ使える
    private let canvasSize = CGSize(width: 40000, height: 40000)
    /// 第2版までの原稿の広さ（古いデータを中央へ移すときに使う）
    private let legacyCanvasSide: CGFloat = 6000

    init(model: BoardModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    // MARK: ライフサイクル

    override func viewDidLoad() {
        super.viewDidLoad()

        overrideUserInterfaceStyle = .light
        view.backgroundColor = UIColor(white: 0.85, alpha: 1)

        canvasView.frame = view.bounds
        canvasView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        canvasView.drawingPolicy = .pencilOnly
        canvasView.contentInsetAdjustmentBehavior = .never
        canvasView.contentSize = canvasSize
        canvasView.minimumZoomScale = 0.05
        canvasView.maximumZoomScale = 5.0
        canvasView.bouncesZoom = true
        canvasView.delegate = self
        view.addSubview(canvasView)

        originalPanTouchTypes = canvasView.panGestureRecognizer.allowedTouchTypes

        // 下敷き。左上を基準に拡大縮小する
        contentView.bounds = CGRect(origin: .zero, size: canvasSize)
        contentView.layer.anchorPoint = .zero
        contentView.layer.position = .zero
        contentView.backgroundColor = .white
        contentView.isUserInteractionEnabled = false
        canvasView.insertSubview(contentView, at: 0)

        // 上のレイヤー用の板。触れない透明な板なので、描く・動かす操作はそのまま下へ通る
        topView.bounds = CGRect(origin: .zero, size: canvasSize)
        topView.layer.anchorPoint = .zero
        topView.layer.position = .zero
        topView.backgroundColor = .clear
        topView.isUserInteractionEnabled = false
        canvasView.addSubview(topView)

        gridView.frame = contentView.bounds
        gridView.isUserInteractionEnabled = false
        gridView.backgroundColor = UIColor(patternImage: Self.gridTile())
        contentView.addSubview(gridView)

        connectorLayer.frame = contentView.bounds
        connectorLayer.fillColor = nil
        connectorLayer.strokeColor = UIColor(white: 0.4, alpha: 1).cgColor
        connectorLayer.lineWidth = 2
        contentView.layer.addSublayer(connectorLayer)

        selectionView.isUserInteractionEnabled = false
        selectionView.backgroundColor = .clear
        selectionView.layer.borderColor = UIColor.systemBlue.cgColor
        selectionView.isHidden = true
        topView.addSubview(selectionView)

        // 四隅のサイズ変更つまみ（白丸）。順に 左上・右上・左下・右下
        for _ in 0..<4 {
            let h = UIView()
            h.isUserInteractionEnabled = false
            h.backgroundColor = .white
            h.layer.borderColor = UIColor.systemBlue.cgColor
            h.isHidden = true
            topView.addSubview(h)
            handleViews.append(h)
        }

        // 回転用のつまみ（部品の上に出る青い丸）
        rotateHandleView.isUserInteractionEnabled = false
        rotateHandleView.backgroundColor = .systemBlue
        rotateHandleView.layer.borderColor = UIColor.white.cgColor
        rotateHandleView.isHidden = true
        topView.addSubview(rotateHandleView)

        // 指（ペンOFF時は Pencil も）で部品を選ぶ・動かす
        tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        canvasView.addGestureRecognizer(tap)

        itemPan = UIPanGestureRecognizer(target: self, action: #selector(handleItemPan(_:)))
        itemPan.maximumNumberOfTouches = 1
        itemPan.delegate = self
        canvasView.addGestureRecognizer(itemPan)
        canvasView.panGestureRecognizer.require(toFail: itemPan)

        // 部品を長押し → 重なり・変形・編集・削除などのメニュー
        objectLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleObjectLongPress(_:)))
        objectLongPress.minimumPressDuration = 0.4
        objectLongPress.delegate = self
        canvasView.addGestureRecognizer(objectLongPress)

        objectMenuInteraction = UIEditMenuInteraction(delegate: self)
        view.addInteraction(objectMenuInteraction)

        loupe.isHidden = true
        loupe.onFrameChange = { [weak self] in
            self?.scheduleLoupeUpdate()
        }
        view.addSubview(loupe)

        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncFromModel()
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )

        bootstrap()
        syncFromModel()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        toolPicker.addObserver(canvasView)
        updateMode()
        suppressSystemMenus()
    }

    /// ペン部品が自前で持っている長押しメニュー（Select All / Insert Space）を止める。
    /// メニューの仕掛けと、それを呼び出す長押しの両方を外す
    private func suppressSystemMenus() {
        stripSystemMenus(in: canvasView)
    }

    private func stripSystemMenus(in root: UIView) {
        if root === contentView || root === topView {
            return
        }
        for interaction in root.interactions where interaction is UIEditMenuInteraction {
            root.removeInteraction(interaction)
        }
        for g in root.gestureRecognizers ?? [] {
            if g === objectLongPress || g === canvasView.drawingGestureRecognizer {
                continue
            }
            // 長く押してから反応する種類だけ止める（すぐ反応する移動用のものは残す）
            if let long = g as? UILongPressGestureRecognizer, long.minimumPressDuration >= 0.3 {
                long.isEnabled = false
            }
        }
        for sub in root.subviews {
            stripSystemMenus(in: sub)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }

        if !didInitialLayout {
            didInitialLayout = true
            loupe.frame = CGRect(
                x: view.bounds.midX - 180,
                y: view.bounds.midY - 110,
                width: 360,
                height: 220
            )
        } else {
            loupe.clampToSuperview()
        }
        if pendingCenter {
            pendingCenter = false
            centerOnContent()
        }
        scheduleLoupeUpdate()
    }

    @objc private func appWillResignActive() {
        saveNow()
    }

    private static func gridTile() -> UIImage {
        let sp = BoardRenderer.gridSpacing
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: sp, height: sp))
        return renderer.image { _ in
            UIColor(white: 0.78, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: sp / 2 - 1.5, y: sp / 2 - 1.5, width: 3, height: 3)).fill()
        }
    }

    // MARK: ボードの読み込み・保存・切替

    private func bootstrap() {
        var list = BoardStore.loadIndex()
        if list.isEmpty {
            let meta = BoardMeta(id: UUID(), name: "ボード 1", modified: Date())
            // 第1版で描いた内容があれば引き継ぐ
            let old = BoardStore.docs.appendingPathComponent("board.drawing")
            if let d = try? Data(contentsOf: old), let drawing = try? PKDrawing(data: d) {
                BoardStore.saveDrawing(drawing, id: meta.id)
            }
            list = [meta]
            BoardStore.saveIndex(list)
        }
        boards = list
        var latest = list[0]
        for b in list where b.modified > latest.modified {
            latest = b
        }
        load(boardID: latest.id)
    }

    /// いま描き込むレイヤー
    private var activeLayerID: UUID {
        if let a = data.activeLayer, data.layerList.contains(where: { $0.id == a }) {
            return a
        }
        return data.layerList.first?.id ?? fallbackLayerID
    }

    /// 全レイヤーの手書き（作業レイヤーは画面上の最新を使う）
    private func currentDrawings() -> [UUID: PKDrawing] {
        var all = drawings
        all[activeLayerID] = canvasView.drawing
        return all
    }

    private func load(boardID id: UUID) {
        boardID = id
        selectedID = nil
        connectFrom = nil
        sceneIndex = -1
        data = BoardStore.loadData(id)

        images = [:]
        for item in data.items where item.kind == .image {
            if let ref = item.fileRef, images[ref] == nil {
                images[ref] = UIImage(contentsOfFile: BoardStore.fileURL(ref, board: id).path)
            }
        }

        // 第4版までの手書き（1枚だけ）。レイヤー導入後は読むだけで、書き換えない
        var legacy = BoardStore.loadDrawing(id)
        if data.canvasVersion == nil {
            // 旧キャンバス（6000×6000）のデータを、新しい広いキャンバスの中央へ1回だけ移す
            let shift = (canvasSize.width - legacyCanvasSide) / 2
            if !legacy.strokes.isEmpty {
                legacy = legacy.transformed(using: CGAffineTransform(translationX: shift, y: shift))
            }
            for i in data.items.indices {
                data.items[i].frame.origin.x += shift
                data.items[i].frame.origin.y += shift
            }
            for i in data.scenes.indices {
                data.scenes[i].center.x += shift
                data.scenes[i].center.y += shift
            }
            data.canvasVersion = 2
            BoardStore.saveDrawing(legacy, id: id)
            BoardStore.saveData(data, id: id)
        }

        if data.layerList.isEmpty {
            // レイヤーの無いボードは、今ある内容をそのまま「レイヤー 1」に入れる。
            // 元の手書きファイル（drawing.data）は消さずに残す
            let first = BoardLayer(name: "レイヤー 1")
            data.layers = [first]
            data.activeLayer = first.id
            for i in data.items.indices {
                data.items[i].layer = first.id
            }
            BoardStore.saveInk(legacy, layer: first.id, board: id)
            BoardStore.saveData(data, id: id)
        }

        // レイヤーの記録が無い部品は、いちばん下のレイヤーに所属させておく
        var fixedLayers = false
        for i in data.items.indices {
            let resolved = data.layerID(of: data.items[i])
            if data.items[i].layer != resolved {
                data.items[i].layer = resolved
                fixedLayers = true
            }
        }
        if data.activeLayer != activeLayerID {
            data.activeLayer = activeLayerID
            fixedLayers = true
        }
        if var list = data.layers, let i = list.firstIndex(where: { $0.id == activeLayerID }), !list[i].visible {
            list[i].visible = true
            data.layers = list
            fixedLayers = true
        }
        if fixedLayers {
            BoardStore.saveData(data, id: id)
        }

        drawings = [:]
        for layer in data.layerList {
            drawings[layer.id] = BoardStore.loadInk(layer.id, board: id)
        }

        canvasView.drawing = drawings[activeLayerID] ?? PKDrawing()
        canvasView.undoManager?.removeAllActions()

        for (_, v) in itemViews {
            v.removeFromSuperview()
        }
        itemViews = [:]
        for (_, v) in pdfViews {
            v.removeFromSuperview()
        }
        pdfViews = [:]
        for (_, v) in inkViews {
            v.removeFromSuperview()
        }
        inkViews = [:]

        updateGridVisibility()
        rebuildInkViews()
        refreshItems()
        publishBoardState()
        publishLayers()
        suppressSystemMenus()

        if didInitialLayout {
            centerOnContent()
        } else {
            pendingCenter = true
        }
    }

    private func publishBoardState() {
        model.boards = boards
        model.currentBoardID = boardID
        model.boardName = boards.first(where: { $0.id == boardID })?.name ?? ""
        if model.showGrid != data.showGrid {
            model.showGrid = data.showGrid
        }
        if model.scenes != data.scenes {
            model.scenes = data.scenes
        }
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.saveNow()
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func saveNow() {
        saveWorkItem?.cancel()
        guard let id = boardID else { return }
        // 手書きは作業レイヤーの分だけ書く（他のレイヤーは切り替え時に保存済み）
        let active = activeLayerID
        let ink = canvasView.drawing
        drawings[active] = ink
        BoardStore.saveInk(ink, layer: active, board: id)
        BoardStore.saveData(data, id: id)
        if let i = boards.firstIndex(where: { $0.id == id }) {
            boards[i].modified = Date()
            BoardStore.saveIndex(boards)
        }
    }

    // MARK: レイヤー

    private func publishLayers() {
        let list = data.layerList
        if model.layers != list {
            model.layers = list
        }
        let active = activeLayerID
        if model.activeLayerID != active {
            model.activeLayerID = active
        }
    }

    /// 作業レイヤー以外の手書きを表示するビューを作り直す
    private func rebuildInkViews() {
        let layers = data.layerList
        let active = activeLayerID
        let ids = Set(layers.map { $0.id })
        for (id, v) in inkViews where !ids.contains(id) || id == active {
            v.removeFromSuperview()
            inkViews[id] = nil
        }
        for layer in layers where layer.id != active {
            let ink = drawings[layer.id] ?? PKDrawing()
            if ink.strokes.isEmpty {
                if let v = inkViews[layer.id] {
                    v.removeFromSuperview()
                    inkViews[layer.id] = nil
                }
                continue
            }
            let v: InkTileView
            if let existing = inkViews[layer.id] {
                v = existing
            } else {
                v = InkTileView()
                inkViews[layer.id] = v
            }
            v.setDrawing(ink)
        }
    }

    /// レイヤーの順番どおりにビューを重ね直す。
    /// 作業レイヤーまでは PencilKit の線の下、それより上のレイヤーは線の手前に置く
    private func arrangeViews() {
        let layers = data.layerList
        let active = activeLayerID
        let activeIndex = layers.firstIndex(where: { $0.id == active }) ?? 0
        var byLayer: [UUID: [BoardItem]] = [:]
        for item in data.items {
            if let lid = data.layerID(of: item) {
                byLayer[lid, default: []].append(item)
            }
        }
        // 下の板（PencilKit の線より下）と上の板（線より手前）に、それぞれ並べたい順を作る
        var wantBottom: [UIView] = []
        var wantTop: [UIView] = []
        for (index, layer) in layers.enumerated() {
            let isBottom = (index <= activeIndex)
            for item in byLayer[layer.id] ?? [] {
                var target: UIView?
                if let v = itemViews[item.id] {
                    target = v
                } else if let p = pdfViews[item.id] {
                    target = p
                }
                guard let v = target else { continue }
                v.isHidden = !layer.visible
                if layer.visible {
                    if isBottom {
                        wantBottom.append(v)
                    } else {
                        wantTop.append(v)
                    }
                }
            }
            if let ink = inkViews[layer.id] {
                ink.isHidden = !layer.visible
                if layer.visible {
                    if isBottom {
                        wantBottom.append(ink)
                    } else {
                        wantTop.append(ink)
                    }
                }
            }
        }
        applyOrder(wantBottom, in: contentView)
        applyOrder(wantTop, in: topView)

        topView.bringSubviewToFront(selectionView)
        for h in handleViews {
            topView.bringSubviewToFront(h)
        }
        topView.bringSubviewToFront(rotateHandleView)
    }

    /// 並びがすでに合っていれば何もしない（付け直すとPDFや手書きのタイルが描き直しになるため）
    private func applyOrder(_ wanted: [UIView], in container: UIView) {
        let managed = Set(wanted.map { ObjectIdentifier($0) })
        let current = container.subviews.filter { managed.contains(ObjectIdentifier($0)) }
        if current.count == wanted.count && zip(current, wanted).allSatisfy({ $0 === $1 }) {
            return
        }
        // 同じ親に付け直すと、いちばん手前へ移る。順に付け直すことで並びを作る
        for v in wanted {
            container.addSubview(v)
        }
    }

    /// レイヤーを操作した後の共通処理。取り消し履歴は、レイヤー構成が変わると食い違うので消す
    private func layersChanged() {
        canvasView.undoManager?.removeAllActions()
        rebuildInkViews()
        refreshItems()
        publishLayers()
        saveNow()
    }

    /// レイヤー一覧でレイヤーを選んだとき。
    /// 部品を選んだままなら、その部品を選んだレイヤーへ移してから切り替える
    func setActiveLayer(_ id: UUID) {
        guard let target = data.layerList.first(where: { $0.id == id }) else { return }
        if let item = selectedItem, data.layerID(of: item) != id {
            let movingID = item.id
            if let i = data.items.firstIndex(where: { $0.id == movingID }) {
                var moved = data.items.remove(at: i)
                moved.layer = id
                // 移した先のレイヤーでは、いちばん手前に置く
                data.items.append(moved)
            }
            if id != activeLayerID {
                switchActiveLayer(to: id, announce: false)
            } else {
                layersChanged()
            }
            select(movingID)
            setHint("選択中の部品を「\(target.name)」へ移しました")
            return
        }
        switchActiveLayer(to: id, announce: false)
    }

    private func switchActiveLayer(to id: UUID, announce: Bool) {
        guard id != activeLayerID, var list = data.layers,
              let i = list.firstIndex(where: { $0.id == id }) else {
            return
        }
        // いまの作業レイヤーの手書きを保存してから切り替える
        saveNow()
        list[i].visible = true
        data.layers = list
        data.activeLayer = id
        select(nil)
        canvasView.drawing = drawings[id] ?? PKDrawing()
        layersChanged()
        if announce {
            setHint("「\(list[i].name)」に切り替えました")
        }
    }

    func addLayer() {
        saveNow()
        var list = data.layerList
        let layer = BoardLayer(name: "レイヤー \(list.count + 1)")
        list.append(layer)
        data.layers = list
        data.activeLayer = layer.id
        drawings[layer.id] = PKDrawing()
        select(nil)
        canvasView.drawing = PKDrawing()
        layersChanged()
        setHint("「\(layer.name)」を追加しました")
    }

    func deleteLayer(_ id: UUID) {
        var list = data.layerList
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        guard list.count > 1 else {
            setHint("最後の1枚は削除できません")
            return
        }
        saveNow()
        let wasActive = (id == activeLayerID)

        // このレイヤーの部品と、そこにつながる線を消す
        let removed = Set(data.items.filter { data.layerID(of: $0) == id }.map { $0.id })
        data.items.removeAll { removed.contains($0.id) }
        data.connectors.removeAll { removed.contains($0.from) || removed.contains($0.to) }

        list.remove(at: index)
        drawings[id] = nil
        if let board = boardID {
            BoardStore.deleteInk(id, board: board)
        }

        if wasActive {
            let next = min(index, list.count - 1)
            list[next].visible = true
            data.layers = list
            data.activeLayer = list[next].id
            canvasView.drawing = drawings[list[next].id] ?? PKDrawing()
        } else {
            data.layers = list
        }
        select(nil)
        layersChanged()
    }

    func renameLayer(_ id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var list = data.layers,
              let i = list.firstIndex(where: { $0.id == id }) else {
            return
        }
        list[i].name = trimmed
        data.layers = list
        publishLayers()
        scheduleSave()
    }

    func toggleLayerVisible(_ id: UUID) {
        guard let current = data.layerList.first(where: { $0.id == id }) else { return }
        if current.visible && id == activeLayerID {
            // 描き込み中のレイヤーを隠すときは、先に別の表示中レイヤーへ移る
            guard let other = data.layerList.last(where: { $0.id != id && $0.visible }) else {
                setHint("表示中のレイヤーが1枚だけなので隠せません")
                return
            }
            switchActiveLayer(to: other.id, announce: false)
        }
        guard var list = data.layers, let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].visible = !current.visible
        data.layers = list
        select(nil)
        layersChanged()
    }

    /// 並べ替え。ids は下のレイヤーから順
    func setLayerOrder(_ ids: [UUID]) {
        let list = data.layerList
        var reordered: [BoardLayer] = []
        for id in ids {
            if let layer = list.first(where: { $0.id == id }) {
                reordered.append(layer)
            }
        }
        // 念のため、渡されなかったレイヤーがあれば末尾に残す
        for layer in list where !reordered.contains(where: { $0.id == layer.id }) {
            reordered.append(layer)
        }
        guard reordered.count == list.count else { return }
        saveNow()
        data.layers = reordered
        layersChanged()
    }

    func newBoard() {
        saveNow()
        let meta = BoardMeta(id: UUID(), name: "ボード \(boards.count + 1)", modified: Date())
        boards.append(meta)
        BoardStore.saveIndex(boards)
        load(boardID: meta.id)
    }

    func openBoard(_ id: UUID) {
        guard id != boardID, boards.contains(where: { $0.id == id }) else { return }
        saveNow()
        load(boardID: id)
    }

    func deleteBoard(_ id: UUID) {
        let wasCurrent = (id == boardID)
        if wasCurrent {
            saveWorkItem?.cancel()
        }
        boards.removeAll { $0.id == id }
        BoardStore.deleteBoard(id)
        if boards.isEmpty {
            boards = [BoardMeta(id: UUID(), name: "ボード 1", modified: Date())]
        }
        BoardStore.saveIndex(boards)
        if wasCurrent {
            load(boardID: boards[0].id)
        } else {
            publishBoardState()
        }
    }

    func renameBoard(_ name: String) {
        if let id = boardID {
            renameBoard(id: id, name: name)
        }
    }

    func renameBoard(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = boards.firstIndex(where: { $0.id == id }) else { return }
        boards[i].name = trimmed
        BoardStore.saveIndex(boards)
        publishBoardState()
    }

    func duplicateCurrentBoard() {
        if let id = boardID {
            duplicateBoard(id, open: true)
        }
    }

    func duplicateBoard(_ id: UUID, open: Bool) {
        guard let source = boards.first(where: { $0.id == id }) else { return }
        if id == boardID {
            saveNow()
        }
        let copy = BoardMeta(id: UUID(), name: source.name + " のコピー", modified: Date())
        guard BoardStore.copyBoard(from: id, to: copy.id) else {
            setHint("複製できませんでした")
            return
        }
        boards.append(copy)
        BoardStore.saveIndex(boards)
        if open {
            load(boardID: copy.id)
            setHint("「\(copy.name)」として複製しました")
        } else {
            publishBoardState()
        }
    }

    /// いちばん手前に出ている画面の上に重ねて表示する（ボード一覧を開いたままでも出せるように）
    private func presentOnTop(_ controller: UIViewController) {
        var top: UIViewController = self
        while let next = top.presentedViewController {
            top = next
        }
        top.present(controller, animated: true)
    }

    func importBoardFile() {
        pickerPurpose = .boardFile
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
        picker.delegate = self
        presentOnTop(picker)
    }

    private func importBoard(from url: URL) {
        guard let bytes = try? Data(contentsOf: url), let meta = BoardPackage.unpack(bytes) else {
            setHint("ボードファイルとして読み込めませんでした")
            return
        }
        saveNow()
        boards.append(meta)
        BoardStore.saveIndex(boards)
        load(boardID: meta.id)
        setHint("「\(meta.name)」を読み込みました")
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pickerPurpose = .attach
    }

    // MARK: 画面側の設定を反映

    private func syncFromModel() {
        let viewing = model.isViewing
        let pen = model.penOn
        if lastViewing != viewing || lastPen != pen {
            lastViewing = viewing
            lastPen = pen
            updateMode()
        }

        let showLoupe = viewing && model.loupeVisible
        let mag = CGFloat(model.magnification)
        if loupe.isHidden == showLoupe || magnification != mag {
            loupe.isHidden = !showLoupe
            magnification = mag
            scheduleLoupeUpdate()
        }

        if data.showGrid != model.showGrid {
            data.showGrid = model.showGrid
            updateGridVisibility()
            scheduleSave()
            scheduleLoupeUpdate()
        }

        if !model.connectMode && connectFrom != nil {
            connectFrom = nil
        }
    }

    private func updateMode() {
        let viewing = model.isViewing
        let drawEnabled = !viewing && model.penOn

        canvasView.drawingGestureRecognizer.isEnabled = drawEnabled

        let fingerOnly = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let fingerAndPencil = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]

        if drawEnabled {
            canvasView.panGestureRecognizer.allowedTouchTypes = originalPanTouchTypes
            tap.allowedTouchTypes = fingerOnly
            itemPan.allowedTouchTypes = fingerOnly
            objectLongPress.allowedTouchTypes = fingerOnly
        } else {
            // ペンOFF・閲覧モードでは Pencil も指と同じ扱いにする
            canvasView.panGestureRecognizer.allowedTouchTypes = fingerAndPencil
            tap.allowedTouchTypes = fingerAndPencil
            itemPan.allowedTouchTypes = fingerAndPencil
            objectLongPress.allowedTouchTypes = fingerAndPencil
        }

        tap.isEnabled = !viewing
        itemPan.isEnabled = !viewing
        objectLongPress.isEnabled = !viewing

        toolPicker.setVisible(drawEnabled, forFirstResponder: canvasView)
        if drawEnabled {
            canvasView.becomeFirstResponder()
        }
        if viewing {
            select(nil)
        }
        updateSelectionOverlay()
        suppressSystemMenus()
    }

    private func setHint(_ text: String?) {
        hintWorkItem?.cancel()
        if model.hint != text {
            model.hint = text
        }
        guard text != nil else { return }
        let item = DispatchWorkItem { [weak self] in
            if self?.model.hint != nil {
                self?.model.hint = nil
            }
        }
        hintWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    // MARK: データ変更と取り消し

    private var selectedItem: BoardItem? {
        guard let id = selectedID else { return nil }
        return data.items.first(where: { $0.id == id })
    }

    private func mutate(_ change: (inout BoardData) -> Void) {
        let before = data
        var copy = data
        change(&copy)
        guard copy != before else { return }
        data = copy
        registerUndo(before)
        afterDataChange()
    }

    private func registerUndo(_ snapshot: BoardData) {
        canvasView.undoManager?.registerUndo(withTarget: self) { target in
            let current = target.data
            target.data = snapshot
            target.registerUndo(current)
            target.afterDataChange()
        }
    }

    private func updateGridVisibility() {
        // 縮小しすぎると点が詰まって見づらいので、小さい倍率では隠す
        gridView.isHidden = !data.showGrid || canvasView.zoomScale < 0.15
    }

    private func afterDataChange() {
        updateGridVisibility()
        refreshItems()
        if model.scenes != data.scenes {
            model.scenes = data.scenes
        }
        if model.showGrid != data.showGrid {
            model.showGrid = data.showGrid
        }
        scheduleSave()
    }

    func undo() {
        canvasView.undoManager?.undo()
    }

    func redo() {
        canvasView.undoManager?.redo()
    }

    // MARK: 部品の表示更新

    /// 部品のビューを、位置・大きさ・回転・反転に合わせて置く
    private func place(_ target: UIView, for item: BoardItem) {
        let b = CGRect(origin: .zero, size: item.frame.size)
        if target.bounds != b {
            target.bounds = b
        }
        let c = item.centerPoint
        if target.center != c {
            target.center = c
        }
        let t = item.visualTransform
        if target.transform != t {
            target.transform = t
        }
    }

    private func refreshItems() {
        let ids = Set(data.items.map { $0.id })
        for (id, v) in itemViews where !ids.contains(id) {
            v.removeFromSuperview()
            itemViews[id] = nil
        }
        for (id, v) in pdfViews where !ids.contains(id) {
            v.removeFromSuperview()
            pdfViews[id] = nil
        }
        let zoom = canvasView.zoomScale
        let screenScale = view.window?.screen.scale ?? 2.0
        for item in data.items {
            if item.kind == .pdf {
                let p: PDFTileView
                if let existing = pdfViews[item.id] {
                    p = existing
                } else {
                    p = PDFTileView(frame: item.frame, ref: item.fileRef, page: item.page ?? 0, board: boardID)
                    pdfViews[item.id] = p
                }
                p.setCrop(item.cropRect)
                place(p, for: item)
                continue
            }

            let v: ItemView
            if let existing = itemViews[item.id] {
                v = existing
            } else {
                v = ItemView(item: item)
                v.boardID = boardID
                v.imageProvider = { [weak self] ref in
                    self?.images[ref]
                }
                itemViews[item.id] = v
            }
            if v.item != item {
                v.item = item
            }
            place(v, for: item)
            v.updateScale(zoom: zoom, screenScale: screenScale)
        }
        if let sel = selectedID, !ids.contains(sel) {
            selectedID = nil
        }
        // 親ビューへの取り付けと重なり順は、レイヤー順に合わせてここでまとめて行う
        arrangeViews()
        updateConnectors()
        updateSelectionOverlay()
        publishSelection()
        scheduleLoupeUpdate()
    }

    private func updateConnectors() {
        connectorLayer.path = BoardRenderer.connectorPath(data).cgPath
    }

    private func publishSelection() {
        let item = selectedItem
        let kind = item?.kind
        if model.selectedKind != kind {
            model.selectedKind = kind
        }
        let locked = item?.isLocked ?? false
        if model.selectedLocked != locked {
            model.selectedLocked = locked
        }
        let free = item?.freeAspect ?? false
        if model.selectedFreeAspect != free {
            model.selectedFreeAspect = free
        }
    }

    private func select(_ id: UUID?) {
        selectedID = id
        updateSelectionOverlay()
        publishSelection()
        if id != nil && !didShowMenuHint && !model.connectMode {
            didShowMenuHint = true
            setHint("部品を長押しすると、重なり・変形・編集・削除のメニューが出ます")
        }
    }

    /// 四隅の番号（0 左上・1 右上・2 左下・3 右下）から、横と縦の向きを返す
    private func cornerSigns(_ i: Int) -> (x: CGFloat, y: CGFloat) {
        (x: (i % 2 == 0) ? -1 : 1, y: (i < 2) ? -1 : 1)
    }

    private func cornerCenter(_ item: BoardItem, _ i: Int) -> CGPoint {
        let s = cornerSigns(i)
        let local = CGPoint(
            x: s.x < 0 ? item.frame.minX : item.frame.maxX,
            y: s.y < 0 ? item.frame.minY : item.frame.maxY
        )
        return item.toWorld(local)
    }

    private func rotateHandleCenter(_ item: BoardItem) -> CGPoint {
        let z = max(0.01, canvasView.zoomScale)
        return item.toWorld(CGPoint(x: item.frame.midX, y: item.frame.minY - 40 / z))
    }

    private func isNear(_ p: CGPoint, _ c: CGPoint) -> Bool {
        let z = max(0.01, canvasView.zoomScale)
        return hypot(p.x - c.x, p.y - c.y) <= 30 / z
    }

    private func positionHandle(_ handle: UIView, at c: CGPoint, zoom z: CGFloat) {
        let s = 22 / z
        handle.bounds = CGRect(x: 0, y: 0, width: s, height: s)
        handle.center = c
        handle.layer.cornerRadius = s / 2
        handle.layer.borderWidth = 2 / z
    }

    private func updateSelectionOverlay() {
        guard let item = selectedItem, !model.isViewing else {
            selectionView.isHidden = true
            rotateHandleView.isHidden = true
            for h in handleViews {
                h.isHidden = true
            }
            return
        }
        let z = max(0.01, canvasView.zoomScale)
        let isLocked = item.isLocked
        selectionView.isHidden = false
        rotateHandleView.isHidden = isLocked
        selectionView.layer.borderColor = (isLocked ? UIColor.systemOrange : UIColor.systemBlue).cgColor
        selectionView.layer.borderWidth = 2 / z

        // 枠は部品と同じ角度に回す
        selectionView.transform = .identity
        selectionView.bounds = CGRect(x: 0, y: 0, width: item.frame.width + 6 / z, height: item.frame.height + 6 / z)
        selectionView.center = item.centerPoint
        selectionView.transform = CGAffineTransform(rotationAngle: item.angle)
        topView.bringSubviewToFront(selectionView)

        for (i, h) in handleViews.enumerated() {
            h.isHidden = isLocked
            positionHandle(h, at: cornerCenter(item, i), zoom: z)
            topView.bringSubviewToFront(h)
        }
        positionHandle(rotateHandleView, at: rotateHandleCenter(item), zoom: z)
        topView.bringSubviewToFront(rotateHandleView)
    }


    /// 指の位置にある部品を、手前のレイヤーから順に探す。隠したレイヤーは対象外
    private func hitItem(at p: CGPoint, includeLocked: Bool = true, activeOnly: Bool = false) -> BoardItem? {
        let slop = 8 / max(0.01, canvasView.zoomScale)
        let active = activeLayerID
        for layer in data.layerList.reversed() where layer.visible {
            if activeOnly && layer.id != active {
                continue
            }
            for item in data.items.reversed() where data.layerID(of: item) == layer.id {
                if !includeLocked && item.isLocked {
                    continue
                }
                // 回転している部品は、回転前の座標に直してから当たり判定する
                if item.frame.insetBy(dx: -slop, dy: -slop).contains(item.toLocal(p)) {
                    return item
                }
            }
        }
        return nil
    }

    /// 別のレイヤーの部品に触れたら、そのレイヤーを作業レイヤーにする
    private func activateLayer(of item: BoardItem) {
        if let lid = data.layerID(of: item), lid != activeLayerID {
            switchActiveLayer(to: lid, announce: true)
        }
    }

    // MARK: タップ・ドラッグ

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let p = g.location(in: contentView)
        let hit = hitItem(at: p)
        if let touched = hit {
            activateLayer(of: touched)
        }

        if model.connectMode {
            guard let target = hit else {
                connectFrom = nil
                select(nil)
                setHint("つなぎたい部品をタップしてください")
                return
            }
            if let from = connectFrom, from != target.id {
                mutate { d in
                    let exists = d.connectors.contains {
                        ($0.from == from && $0.to == target.id) || ($0.from == target.id && $0.to == from)
                    }
                    if !exists {
                        d.connectors.append(BoardConnector(from: from, to: target.id))
                    }
                }
                connectFrom = nil
                select(target.id)
                setHint("つなぎました。続けて別の部品をタップできます")
            } else {
                connectFrom = target.id
                select(target.id)
                setHint("つなぐ相手をタップしてください")
            }
            return
        }

        if let target = hit {
            if target.id == selectedID {
                activate(target, at: p)
            } else {
                select(target.id)
            }
        } else {
            select(nil)
        }
    }

    /// 選択済みの部品をもう一度タップしたときの動作
    private func activate(_ item: BoardItem, at p: CGPoint) {
        switch item.kind {
        case .text, .sticky, .shape:
            if item.kind == .shape && (item.shape == .line || item.shape == .arrow) {
                return
            }
            editText(of: item.id)
        case .table:
            let rows = max(1, item.rows)
            let cols = max(1, item.cols)
            let col = min(cols - 1, max(0, Int((p.x - item.frame.minX) / (item.frame.width / CGFloat(cols)))))
            let row = min(rows - 1, max(0, Int((p.y - item.frame.minY) / (item.frame.height / CGFloat(rows)))))
            let index = row * cols + col
            let cells = ItemRenderer.normalizedCells(item)
            let id = item.id
            presentTextEditor(title: "セルを編集", text: cells[index]) { [weak self] newText in
                self?.mutate { d in
                    if let i = d.items.firstIndex(where: { $0.id == id }) {
                        var c = ItemRenderer.normalizedCells(d.items[i])
                        if index < c.count {
                            c[index] = newText
                        }
                        d.items[i].cells = c
                    }
                }
            }
        case .file:
            if let ref = item.fileRef, let id = boardID {
                previewURL = BoardStore.fileURL(ref, board: id)
                let ql = QLPreviewController()
                ql.dataSource = self
                present(ql, animated: true)
            }
        case .image, .pdf:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === objectLongPress {
            // 部品の上を長押ししたときだけ反応する。何も無い所はペン部品の標準メニューに任せる
            if model.isViewing {
                return false
            }
            if hitItem(at: objectLongPress.location(in: contentView)) != nil {
                return true
            }
            // 部品の無い所：ペンが使える状態なら、手書き用のメニューを出せるか後で確かめる
            return model.penOn
        }
        guard gestureRecognizer === itemPan else { return true }
        if model.isViewing {
            return false
        }
        // 指を置いた最初の位置で、何をつかんだか判定する
        let p = itemPan.location(in: contentView)
        let t = itemPan.translation(in: contentView)
        let start = CGPoint(x: p.x - t.x, y: p.y - t.y)

        if let sel = selectedItem, !sel.isLocked {
            if isNear(start, rotateHandleCenter(sel)) {
                dragMode = .rotate
                return true
            }
            for i in 0..<4 where isNear(start, cornerCenter(sel, i)) {
                dragCorner = i
                dragMode = .resize
                return true
            }
        }
        // ロック中の部品はつかまない。その上では普通にスクロールできる
        if let hit = hitItem(at: start, includeLocked: false, activeOnly: true) {
            select(hit.id)
            dragMode = .move
            return true
        }
        dragMode = .none
        return false
    }

    /// 部品を長押ししている間は、ペン部品が持つ標準の長押しメニューを出させない
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === objectLongPress else { return false }
        if otherGestureRecognizer === tap || otherGestureRecognizer === itemPan {
            return false
        }
        if otherGestureRecognizer === canvasView.drawingGestureRecognizer {
            return false
        }
        return otherGestureRecognizer is UILongPressGestureRecognizer
    }

    @objc private func handleObjectLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        suppressSystemMenus()
        let point = g.location(in: view)

        if let hit = hitItem(at: g.location(in: contentView)) {
            // 部品の上：部品メニュー
            activateLayer(of: hit)
            select(hit.id)
            menuItemID = hit.id
            inkMenuElements = []
        } else {
            // 部品の無い所：投げ縄で囲んだ手書きがあれば、手書き用のメニュー
            menuItemID = nil
            inkMenuElements = makeInkMenuElements()
            if inkMenuElements.isEmpty {
                return
            }
        }
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: point)
        objectMenuInteraction.presentEditMenu(with: config)
    }

    /// 投げ縄で囲んだ手書きに対して、いま実行できる操作だけを並べる。
    /// ペン部品に「これは今できるか」を聞いて、できるものだけを日本語のメニューにする
    private func makeInkMenuElements() -> [UIMenuElement] {
        guard let responder = UIResponder.currentFirstResponder() else { return [] }
        func can(_ action: Selector) -> Bool {
            responder.target(forAction: action, withSender: nil) != nil
        }
        func item(_ title: String, _ action: Selector, destructive: Bool = false) -> UIAction {
            UIAction(title: title, attributes: destructive ? [.destructive] : []) { _ in
                UIApplication.shared.sendAction(action, to: nil, from: nil, for: nil)
            }
        }
        let cutAction = #selector(UIResponderStandardEditActions.cut(_:))
        let copyAction = #selector(UIResponderStandardEditActions.copy(_:))
        let pasteAction = #selector(UIResponderStandardEditActions.paste(_:))
        let deleteAction = #selector(UIResponderStandardEditActions.delete(_:))
        let duplicateAction = #selector(UIResponderStandardEditActions.duplicate(_:))

        var elements: [UIMenuElement] = []
        if can(cutAction) {
            elements.append(item("カット", cutAction))
        }
        if can(copyAction) {
            elements.append(item("コピー", copyAction))
        }
        if can(duplicateAction) {
            elements.append(item("複製", duplicateAction))
        }
        if can(pasteAction) {
            elements.append(item("手書きを貼り付け", pasteAction))
        }
        if can(deleteAction) {
            elements.append(item("削除", deleteAction, destructive: true))
        }
        return elements
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        if let id = menuItemID, let item = data.items.first(where: { $0.id == id }) {
            return objectMenu(for: item)
        }
        if !inkMenuElements.isEmpty {
            return UIMenu(children: inkMenuElements)
        }
        return nil
    }

    private func menuAction(_ title: String, destructive: Bool = false, _ handler: @escaping (BoardViewController) -> Void) -> UIAction {
        UIAction(title: title, attributes: destructive ? [.destructive] : []) { [weak self] _ in
            if let me = self {
                handler(me)
            }
        }
    }

    /// 長押しで出す部品メニュー
    private func objectMenu(for item: BoardItem) -> UIMenu {
        let isMedia = (item.kind == .image || item.kind == .pdf)

        let order = UIMenu(title: "重なり", children: [
            menuAction("最前面へ") { $0.reorderSelection(.front) },
            menuAction("一つ前へ") { $0.reorderSelection(.forward) },
            menuAction("一つ後ろへ") { $0.reorderSelection(.backward) },
            menuAction("最背面へ") { $0.reorderSelection(.back) }
        ])

        var transformItems: [UIMenuElement] = [
            menuAction("右に90°回転") { $0.rotateSelection(byDegrees: 90) },
            menuAction("左に90°回転") { $0.rotateSelection(byDegrees: -90) },
            menuAction("回転を元に戻す") { $0.resetRotation() },
            menuAction("左右反転") { $0.flipSelection(horizontal: true) },
            menuAction("上下反転") { $0.flipSelection(horizontal: false) }
        ]
        if isMedia {
            transformItems.append(menuAction("トリミング") { $0.cropSelection() })
            transformItems.append(menuAction("トリミングを解除") { $0.resetCrop() })
            let free = item.freeAspect ?? false
            transformItems.append(menuAction(free ? "縦横比を固定する" : "縦横比の固定を外す") { $0.toggleFreeAspect() })
        }
        let transform = UIMenu(title: "変形", children: transformItems)

        let edit = UIMenu(title: "編集", children: [
            menuAction("コピー") { $0.copySelection() },
            menuAction("カット") { $0.cutSelection() },
            menuAction("貼り付け") { $0.pasteClipboard() },
            menuAction("複製") { $0.duplicateSelection() }
        ])

        let other = UIMenu(title: "その他", children: [
            menuAction(item.isLocked ? "ロック解除" : "ロック") { $0.toggleLockSelection() },
            menuAction("接続を解除") { $0.disconnectSelection() }
        ])

        let delete = menuAction("削除", destructive: true) { $0.deleteSelection() }

        return UIMenu(children: [order, transform, edit, other, delete])
    }

    @objc private func handleItemPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            guard let item = selectedItem else { return }
            dragStartFrame = item.frame
            dragStartRotation = item.angle
            dragBefore = data
        case .changed:
            guard let id = selectedID, let index = data.items.firstIndex(where: { $0.id == id }) else { return }
            let t = g.translation(in: contentView)
            let w0 = dragStartFrame.width
            let h0 = dragStartFrame.height
            let c0 = CGPoint(x: dragStartFrame.midX, y: dragStartFrame.midY)

            if dragMode == .move {
                var f = dragStartFrame
                f.origin.x += t.x
                f.origin.y += t.y
                data.items[index].frame = f
            } else if dragMode == .resize {
                // 指の動きを、回転前の向きに直してから幅と高さに反映する
                let a = dragStartRotation
                let s = cornerSigns(dragCorner)
                let d = BoardGeometry.rotateVector(t, by: -a)
                let rawW = w0 + s.x * d.x
                let rawH = h0 + s.y * d.y
                var newW = max(40, rawW)
                var newH = max(20, rawH)
                let kind = data.items[index].kind
                let keepAspect = (kind == .image || kind == .pdf) && !(data.items[index].freeAspect ?? false)
                if keepAspect && w0 > 0 && h0 > 0 {
                    let k = max(max(rawW / w0, rawH / h0), 40 / w0)
                    newW = w0 * k
                    newH = h0 * k
                }
                // つかんだ角の反対側の角が動かないように、中心を求め直す
                let fixedLocal = CGPoint(
                    x: s.x < 0 ? dragStartFrame.maxX : dragStartFrame.minX,
                    y: s.y < 0 ? dragStartFrame.maxY : dragStartFrame.minY
                )
                let fixed = BoardGeometry.rotate(fixedLocal, around: c0, by: a)
                let half = BoardGeometry.rotateVector(CGPoint(x: s.x * newW / 2, y: s.y * newH / 2), by: a)
                let nc = CGPoint(x: fixed.x + half.x, y: fixed.y + half.y)
                data.items[index].frame = CGRect(x: nc.x - newW / 2, y: nc.y - newH / 2, width: newW, height: newH)
            } else if dragMode == .rotate {
                let p = g.location(in: contentView)
                var a = atan2(p.y - c0.y, p.x - c0.x) + CGFloat.pi / 2
                // 90度刻みの近くでは吸い付かせる
                let quarter = CGFloat.pi / 2
                let snapped = (a / quarter).rounded() * quarter
                if abs(a - snapped) < 0.06 {
                    a = snapped
                }
                a = BoardGeometry.normalizeAngle(a)
                data.items[index].rotation = abs(a) < 0.0001 ? nil : a
            }

            let updated = data.items[index]
            if let v = itemViews[id] {
                place(v, for: updated)
            } else if let p = pdfViews[id] {
                place(p, for: updated)
            }
            updateSelectionOverlay()
            updateConnectors()
            scheduleLoupeUpdate()
        case .ended, .cancelled, .failed:
            if let before = dragBefore, before != data {
                registerUndo(before)
                scheduleSave()
                if let id = selectedID, let v = itemViews[id] {
                    v.updateScale(zoom: canvasView.zoomScale, screenScale: view.window?.screen.scale ?? 2.0)
                }
            }
            dragBefore = nil
            dragMode = .none
        default:
            break
        }
    }

    // MARK: 部品の追加

    private var visibleCenter: CGPoint {
        let z = max(0.01, canvasView.zoomScale)
        return CGPoint(
            x: (canvasView.contentOffset.x + canvasView.bounds.width / 2) / z,
            y: (canvasView.contentOffset.y + canvasView.bounds.height / 2) / z
        )
    }

    private func insert(_ item: BoardItem) {
        var newItem = item
        newItem.layer = activeLayerID
        let c = visibleCenter
        // 連続で追加しても重ならないよう少しずらす
        let shift = CGFloat(data.items.count % 6) * 16
        newItem.frame.origin = CGPoint(
            x: c.x - item.frame.width / 2 + shift,
            y: c.y - item.frame.height / 2 + shift
        )
        mutate { d in
            d.items.append(newItem)
        }
        select(newItem.id)
    }

    func addText() {
        var item = BoardItem(kind: .text, frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        item.fontSize = 28
        insert(item)
        editText(of: item.id)
    }

    func addShape(_ kind: ShapeKind) {
        let isLine = (kind == .line || kind == .arrow)
        var item = BoardItem(
            kind: .shape,
            frame: CGRect(x: 0, y: 0, width: isLine ? 240 : 200, height: isLine ? 40 : 140)
        )
        item.shape = kind
        item.colorHex = "007AFF"
        item.fontSize = 20
        insert(item)
    }

    func addSticky() {
        var item = BoardItem(kind: .sticky, frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        item.colorHex = "FFE66D"
        item.fontSize = 20
        insert(item)
        editText(of: item.id)
    }

    func addTable() {
        var item = BoardItem(kind: .table, frame: CGRect(x: 0, y: 0, width: 360, height: 180))
        item.fontSize = 16
        item.rows = 3
        item.cols = 3
        item.cells = Array(repeating: "", count: 9)
        insert(item)
        setHint("表を選んだ状態でセルをタップすると文字を入れられます")
    }

    private func addImage(_ source: UIImage) {
        guard let id = boardID else { return }
        // 大きすぎる写真は縮めて保存する
        let maxSide: CGFloat = 2000
        let longest = max(source.size.width, source.size.height)
        var image = source
        if longest > maxSide {
            let s = maxSide / longest
            let size = CGSize(width: source.size.width * s, height: source.size.height * s)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                source.draw(in: CGRect(origin: .zero, size: size))
            }
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else { return }
        let name = UUID().uuidString + ".jpg"
        try? jpeg.write(to: BoardStore.fileURL(name, board: id), options: .atomic)
        images[name] = image

        let w: CGFloat = 400
        let h = image.size.width > 0 ? w * image.size.height / image.size.width : 300
        var item = BoardItem(kind: .image, frame: CGRect(x: 0, y: 0, width: w, height: h))
        item.fileRef = name
        insert(item)
    }

    func pickPhoto() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else {
            return
        }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage else { return }
            DispatchQueue.main.async {
                self?.addImage(image)
            }
        }
    }

    func pickFile() {
        pickerPurpose = .attach
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if pickerPurpose == .boardFile {
            pickerPurpose = .attach
            if let url = urls.first {
                importBoard(from: url)
            }
            return
        }
        guard let url = urls.first, let id = boardID else { return }
        if url.pathExtension.lowercased() == "pdf" {
            addPDF(from: url)
            return
        }
        if let image = UIImage(contentsOfFile: url.path) {
            addImage(image)
            return
        }
        let name = UUID().uuidString + "-" + url.lastPathComponent
        try? FileManager.default.copyItem(at: url, to: BoardStore.fileURL(name, board: id))
        var item = BoardItem(kind: .file, frame: CGRect(x: 0, y: 0, width: 160, height: 150))
        item.fileRef = name
        item.displayName = url.lastPathComponent
        insert(item)
    }


    /// PDF を読み込む（1ページ = 1部品。写真と同じように動かせる）
    private func addPDF(from url: URL) {
        guard let id = boardID else { return }
        let name = UUID().uuidString + ".pdf"
        let dest = BoardStore.fileURL(name, board: id)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            setHint("PDFを読み込めませんでした")
            return
        }
        guard let doc = CGPDFDocument(dest as CFURL), doc.numberOfPages > 0 else {
            setHint("PDFを開けませんでした")
            return
        }
        let count = min(doc.numberOfPages, 30)
        let c = visibleCenter
        var newItems: [BoardItem] = []
        var area: CGRect?
        var y = c.y
        for i in 0..<count {
            guard let page = doc.page(at: i + 1) else { continue }
            let box = page.getBoxRect(.cropBox)
            guard box.width > 0, box.height > 0 else { continue }
            if newItems.isEmpty {
                y = c.y - box.height / 2
            }
            var item = BoardItem(kind: .pdf, frame: CGRect(x: c.x - box.width / 2, y: y, width: box.width, height: box.height))
            item.fileRef = name
            item.page = i
            item.layer = activeLayerID
            item.displayName = url.lastPathComponent
            newItems.append(item)
            if let a = area {
                area = a.union(item.frame)
            } else {
                area = item.frame
            }
            y += box.height + 40
        }
        guard !newItems.isEmpty, let placed = area else {
            setHint("PDFにページがありません")
            return
        }
        mutate { d in
            d.items.append(contentsOf: newItems)
        }
        select(newItems[0].id)

        // 画面に収まらない大きさなら、全体が見えるように表示を合わせる
        let fit = placed.insetBy(dx: -60, dy: -60)
        let z = canvasView.zoomScale
        if fit.width * z > canvasView.bounds.width || fit.height * z > canvasView.bounds.height {
            let target = min(canvasView.bounds.width / fit.width, canvasView.bounds.height / fit.height)
            setZoom(target, center: CGPoint(x: fit.midX, y: fit.midY))
        }

        if doc.numberOfPages > count {
            setHint("PDFの先頭\(count)ページを読み込みました")
        } else if count > 1 {
            setHint("PDFを\(count)ページ読み込みました（1ページが1つの部品です）")
        } else {
            setHint("PDFを読み込みました")
        }
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        (previewURL ?? BoardStore.docs) as NSURL
    }

    // MARK: 選択中の部品への操作

    private func presentTextEditor(title: String, text: String, onDone: @escaping (String) -> Void) {
        let editor = TextEditController(title: title, text: text)
        editor.onDone = onDone
        let nav = UINavigationController(rootViewController: editor)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private func editText(of id: UUID) {
        guard let item = data.items.first(where: { $0.id == id }) else { return }
        presentTextEditor(title: "文字を編集", text: item.text) { [weak self] newText in
            self?.mutate { d in
                if let i = d.items.firstIndex(where: { $0.id == id }) {
                    d.items[i].text = newText
                }
            }
        }
    }

    func editSelectionText() {
        guard let id = selectedID else { return }
        editText(of: id)
    }

    func setSelectionColor(_ hex: String) {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                d.items[i].colorHex = hex
            }
        }
    }

    func changeFontSize(_ delta: CGFloat) {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                d.items[i].fontSize = min(200, max(8, d.items[i].fontSize + delta))
            }
        }
    }

    /// 重なり順を変える（最前面・一つ前・一つ後ろ・最背面）
    func reorderSelection(_ op: ZOrderOp) {
        guard let id = selectedID else { return }
        mutate { d in
            guard let i = d.items.firstIndex(where: { $0.id == id }) else { return }
            let lid = d.layerID(of: d.items[i])
            // 同じレイヤーにいる部品の位置（下から順）
            let peers = d.items.indices.filter { d.layerID(of: d.items[$0]) == lid }
            guard let pos = peers.firstIndex(of: i), let first = peers.first, let last = peers.last else { return }
            switch op {
            case .front:
                if i != last {
                    let item = d.items.remove(at: i)
                    d.items.insert(item, at: last)
                }
            case .back:
                if i != first {
                    let item = d.items.remove(at: i)
                    d.items.insert(item, at: first)
                }
            case .forward:
                if pos < peers.count - 1 {
                    d.items.swapAt(i, peers[pos + 1])
                }
            case .backward:
                if pos > 0 {
                    d.items.swapAt(i, peers[pos - 1])
                }
            }
        }
    }

    func copySelection() {
        guard let item = selectedItem else { return }
        BoardViewController.clipboardItems = [item]
        BoardViewController.clipboardBoard = boardID
        setHint("コピーしました")
    }

    func cutSelection() {
        guard let item = selectedItem else { return }
        BoardViewController.clipboardItems = [item]
        BoardViewController.clipboardBoard = boardID
        deleteSelection()
        setHint("カットしました")
    }

    /// アプリ内でコピーした部品を貼る。無ければ、他のアプリでコピーした画像や文字を貼る
    func pasteClipboard() {
        guard let board = boardID else { return }
        if let source = BoardViewController.clipboardItems.first {
            var item = source
            item.id = UUID()
            item.locked = nil
            if let ref = item.fileRef {
                // 別のボードからの貼り付けなら、写真やPDFの実体もこちらへ写す
                if let from = BoardViewController.clipboardBoard, from != board {
                    let src = BoardStore.fileURL(ref, board: from)
                    let dst = BoardStore.fileURL(ref, board: board)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        try? FileManager.default.copyItem(at: src, to: dst)
                    }
                }
                if item.kind == .image && images[ref] == nil {
                    images[ref] = UIImage(contentsOfFile: BoardStore.fileURL(ref, board: board).path)
                }
            }
            insert(item)
            return
        }
        let pasteboard = UIPasteboard.general
        if pasteboard.hasImages, let image = pasteboard.image {
            addImage(image)
            return
        }
        if pasteboard.hasStrings, let text = pasteboard.string, !text.isEmpty {
            var item = BoardItem(kind: .text, frame: CGRect(x: 0, y: 0, width: 360, height: 120))
            item.fontSize = 24
            item.text = text
            insert(item)
            return
        }
        setHint("貼り付けるものがありません")
    }

    func rotateSelection(byDegrees degrees: CGFloat) {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                let a = BoardGeometry.normalizeAngle(d.items[i].angle + degrees * CGFloat.pi / 180)
                d.items[i].rotation = abs(a) < 0.0001 ? nil : a
            }
        }
    }

    func resetRotation() {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                d.items[i].rotation = nil
            }
        }
    }

    func flipSelection(horizontal: Bool) {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                if horizontal {
                    d.items[i].flipH = (d.items[i].flipH ?? false) ? nil : true
                } else {
                    d.items[i].flipV = (d.items[i].flipV ?? false) ? nil : true
                }
            }
        }
    }

    func toggleFreeAspect() {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                d.items[i].freeAspect = (d.items[i].freeAspect ?? false) ? nil : true
            }
        }
    }

    func cropSelection() {
        guard let item = selectedItem,
              item.kind == .image || item.kind == .pdf,
              let ref = item.fileRef,
              let board = boardID else {
            return
        }
        var source: UIImage?
        if item.kind == .image {
            source = images[ref]
        } else {
            source = PDFStore.shared.raster(ref: ref, board: board, index: item.page ?? 0)
        }
        guard let image = source else {
            setHint("この部品はトリミングできません")
            return
        }
        let id = item.id
        let editor = CropController(image: image, crop: item.cropRect)
        editor.onDone = { [weak self] newCrop in
            self?.applyCrop(newCrop, to: id)
        }
        let nav = UINavigationController(rootViewController: editor)
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true)
    }

    func resetCrop() {
        guard let id = selectedID else { return }
        applyCrop(CGRect(x: 0, y: 0, width: 1, height: 1), to: id)
    }

    /// 切り抜き範囲を変える。残す部分が原稿上で動かないよう、枠の位置と大きさも合わせて直す
    private func applyCrop(_ newCrop: CGRect, to id: UUID) {
        mutate { d in
            guard let i = d.items.firstIndex(where: { $0.id == id }) else { return }
            let item = d.items[i]
            let old = item.cropRect
            let fullW = item.frame.width / old.width
            let fullH = item.frame.height / old.height
            let fullX = item.frame.minX - old.minX * fullW
            let fullY = item.frame.minY - old.minY * fullH
            let local = CGRect(
                x: fullX + newCrop.minX * fullW,
                y: fullY + newCrop.minY * fullH,
                width: newCrop.width * fullW,
                height: newCrop.height * fullH
            )
            let center = item.toWorld(CGPoint(x: local.midX, y: local.midY))
            d.items[i].frame = CGRect(
                x: center.x - local.width / 2,
                y: center.y - local.height / 2,
                width: local.width,
                height: local.height
            )
            let isFull = newCrop.minX < 0.001 && newCrop.minY < 0.001 && newCrop.width > 0.999 && newCrop.height > 0.999
            d.items[i].crop = isFull ? nil : newCrop
        }
    }

    func toggleLockSelection() {
        guard let id = selectedID else { return }
        mutate { d in
            if let i = d.items.firstIndex(where: { $0.id == id }) {
                let now = d.items[i].locked ?? false
                d.items[i].locked = !now
            }
        }
    }

    func duplicateSelection() {
        guard let item = selectedItem else { return }
        var copy = item
        copy.locked = nil
        copy.id = UUID()
        copy.frame.origin.x += 30
        copy.frame.origin.y += 30
        mutate { d in
            d.items.append(copy)
        }
        select(copy.id)
    }

    func deleteSelection() {
        guard let id = selectedID else { return }
        mutate { d in
            d.items.removeAll { $0.id == id }
            d.connectors.removeAll { $0.from == id || $0.to == id }
        }
        select(nil)
    }

    func disconnectSelection() {
        guard let id = selectedID else { return }
        mutate { d in
            d.connectors.removeAll { $0.from == id || $0.to == id }
        }
    }

    func tableOp(rowDelta: Int, colDelta: Int) {
        guard let id = selectedID else { return }
        mutate { d in
            guard let i = d.items.firstIndex(where: { $0.id == id }), d.items[i].kind == .table else { return }
            let old = d.items[i]
            let oldRows = max(1, old.rows)
            let oldCols = max(1, old.cols)
            let newRows = max(1, oldRows + rowDelta)
            let newCols = max(1, oldCols + colDelta)
            if newRows == oldRows && newCols == oldCols {
                return
            }
            let oldCells = ItemRenderer.normalizedCells(old)
            var cells: [String] = []
            for r in 0..<newRows {
                for c in 0..<newCols {
                    if r < oldRows && c < oldCols {
                        cells.append(oldCells[r * oldCols + c])
                    } else {
                        cells.append("")
                    }
                }
            }
            d.items[i].rows = newRows
            d.items[i].cols = newCols
            d.items[i].cells = cells
            d.items[i].frame.size.width = old.frame.width * CGFloat(newCols) / CGFloat(oldCols)
            d.items[i].frame.size.height = old.frame.height * CGFloat(newRows) / CGFloat(oldRows)
        }
    }

    // MARK: 拡大率・表示位置・シーン

    /// 表示中のレイヤーにある手書きと部品を、すべて囲む長方形
    private func contentBounds() -> CGRect? {
        var result: CGRect?
        for (id, ink) in currentDrawings() where data.isLayerVisible(id) {
            let b = ink.bounds
            if ink.strokes.isEmpty || b.isNull || b.isEmpty || b.isInfinite {
                continue
            }
            if let r = result {
                result = r.union(b)
            } else {
                result = b
            }
        }
        for item in data.items where data.isLayerVisible(data.layerID(of: item)) {
            if let r = result {
                result = r.union(item.visualBounds)
            } else {
                result = item.visualBounds
            }
        }
        return result
    }

    private func centerOn(_ c: CGPoint) {
        let z = canvasView.zoomScale
        let size = canvasView.bounds.size
        let maxX = max(0, canvasSize.width * z - size.width)
        let maxY = max(0, canvasSize.height * z - size.height)
        let offset = CGPoint(
            x: min(max(c.x * z - size.width / 2, 0), maxX),
            y: min(max(c.y * z - size.height / 2, 0), maxY)
        )
        canvasView.setContentOffset(offset, animated: false)
        scheduleLoupeUpdate()
    }

    private func setZoom(_ zoom: CGFloat, center: CGPoint?) {
        let c = center ?? visibleCenter
        let z = min(max(zoom, canvasView.minimumZoomScale), canvasView.maximumZoomScale)
        canvasView.setZoomScale(z, animated: false)
        applyZoom()
        centerOn(c)
        refreshItemScales()
    }

    private func centerOnContent() {
        canvasView.setZoomScale(1.0, animated: false)
        applyZoom()
        if let b = contentBounds() {
            centerOn(CGPoint(x: b.midX, y: b.midY))
        } else {
            centerOn(CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2))
        }
        refreshItemScales()
    }

    func setZoomPercent(_ percent: Int) {
        setZoom(CGFloat(percent) / 100, center: nil)
    }

    func zoomToFit() {
        guard let b = contentBounds()?.insetBy(dx: -60, dy: -60), b.width > 0, b.height > 0 else {
            setHint("表示する内容がまだありません")
            return
        }
        let z = min(canvasView.bounds.width / b.width, canvasView.bounds.height / b.height)
        setZoom(z, center: CGPoint(x: b.midX, y: b.midY))
    }

    func addScene() {
        let scene = BoardScene(
            name: "シーン \(data.scenes.count + 1)",
            center: visibleCenter,
            zoom: canvasView.zoomScale
        )
        data.scenes.append(scene)
        sceneIndex = data.scenes.count - 1
        model.scenes = data.scenes
        scheduleSave()
        setHint("「\(scene.name)」を登録しました")
    }

    func goScene(_ id: UUID) {
        guard let i = data.scenes.firstIndex(where: { $0.id == id }) else { return }
        sceneIndex = i
        let scene = data.scenes[i]
        setZoom(scene.zoom, center: scene.center)
        setHint(scene.name)
    }

    func stepScene(_ delta: Int) {
        let n = data.scenes.count
        guard n > 0 else {
            setHint("シーンがありません。星のボタンで今の表示を登録できます")
            return
        }
        var next = sceneIndex + delta
        if sceneIndex < 0 {
            next = delta > 0 ? 0 : n - 1
        }
        next = ((next % n) + n) % n
        goScene(data.scenes[next].id)
    }

    func deleteScene(_ id: UUID) {
        data.scenes.removeAll { $0.id == id }
        sceneIndex = -1
        model.scenes = data.scenes
        scheduleSave()
    }

    private func applyZoom() {
        let z = canvasView.zoomScale
        contentView.transform = CGAffineTransform(scaleX: z, y: z)
        topView.transform = CGAffineTransform(scaleX: z, y: z)
        let percent = Int((z * 100).rounded())
        if model.zoomPercent != percent {
            model.zoomPercent = percent
        }
        updateGridVisibility()
        updateSelectionOverlay()
    }

    private func refreshItemScales() {
        let zoom = canvasView.zoomScale
        let screenScale = view.window?.screen.scale ?? 2.0
        for (_, v) in itemViews {
            v.updateScale(zoom: zoom, screenScale: screenScale)
        }
    }

    // MARK: 書き出し

    func export(_ kind: ExportKind) {
        let rawName = model.boardName.isEmpty ? "board" : model.boardName
        let safeName = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let folder = FileManager.default.temporaryDirectory
        var out: Data?
        var ext = "png"

        switch kind {
        case .boardFile:
            saveNow()
            ext = "brainboard"
            if let id = boardID {
                out = BoardPackage.pack(board: id, name: rawName)
            }
        case .pptx:
            ext = "pptx"
            out = makePPTX()
            if out == nil {
                setHint("書き出す内容がまだありません")
                return
            }
        case .png, .jpeg, .pdf:
            guard let rect = contentBounds()?.insetBy(dx: -40, dy: -40), rect.width > 0, rect.height > 0 else {
                setHint("書き出す内容がまだありません")
                return
            }
            let allInk = currentDrawings()
            if kind == .pdf {
                ext = "pdf"
                out = BoardRenderer.pdf(rect: rect, drawings: allInk, data: data, images: images, board: boardID)
            } else {
                let scale = min(2.0, sqrt(16_000_000 / (rect.width * rect.height)))
                let image = BoardRenderer.image(rect: rect, scale: scale, drawings: allInk, data: data, images: images, board: boardID)
                if kind == .jpeg {
                    ext = "jpg"
                    out = image.jpegData(compressionQuality: 0.9)
                } else {
                    ext = "png"
                    out = image.pngData()
                }
            }
        }

        guard let bytes = out else {
            setHint("書き出しに失敗しました")
            return
        }
        let url = folder.appendingPathComponent(safeName + "." + ext)
        do {
            try bytes.write(to: url, options: .atomic)
        } catch {
            setHint("書き出しに失敗しました")
            return
        }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = share.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.maxX - 140, y: 60, width: 1, height: 1)
        }
        present(share, animated: true)
    }

    /// パワーポイント形式を作る。シーンがあれば1シーン＝1スライド、無ければ全体を1枚にする
    private func makePPTX() -> Data? {
        let allInk = currentDrawings()
        let viewSize = canvasView.bounds.size
        var rects: [CGRect] = []
        for scene in data.scenes {
            let z = max(0.01, scene.zoom)
            let w = viewSize.width / z
            let h = viewSize.height / z
            rects.append(CGRect(x: scene.center.x - w / 2, y: scene.center.y - h / 2, width: w, height: h))
        }
        if rects.isEmpty {
            guard let whole = contentBounds()?.insetBy(dx: -40, dy: -40) else { return nil }
            rects = [whole]
        }
        var slides: [PPTXSlide] = []
        for rect in rects where rect.width > 0 && rect.height > 0 {
            let scale = min(3.0, sqrt(8_000_000 / (rect.width * rect.height)))
            let image = BoardRenderer.image(rect: rect, scale: scale, drawings: allInk, data: data, images: images, board: boardID)
            if let jpeg = image.jpegData(compressionQuality: 0.9) {
                slides.append(PPTXSlide(jpeg: jpeg, width: Double(rect.width), height: Double(rect.height)))
            }
        }
        if slides.isEmpty {
            return nil
        }
        return PPTXBuilder.make(slides)
    }

    // MARK: 拡大窓の描画

    private func scheduleLoupeUpdate() {
        guard didInitialLayout, !loupe.isHidden else { return }
        guard loupe.bounds.width > 0, loupe.bounds.height > 0 else { return }

        loupeGeneration += 1
        fineWorkItem?.cancel()

        // 描画中に次の要求が来たら、終わってから最新の状態で1回だけ描き直す
        if isRendering {
            needsRender = true
            return
        }
        isRendering = true

        let generation = loupeGeneration
        let drawing = currentDrawings()
        let snapshot = data
        let imageSnapshot = images
        let boardSnapshot = boardID
        let zoom = max(0.01, canvasView.zoomScale)
        let total = zoom * magnification

        // 拡大窓の中心が、原稿のどの位置にあたるかを求める
        let centerInScroll = canvasView.convert(
            CGPoint(x: loupe.frame.midX, y: loupe.frame.midY),
            from: view
        )
        let size = CGSize(
            width: loupe.bounds.width / total,
            height: loupe.bounds.height / total
        )
        let rect = CGRect(
            x: centerInScroll.x / zoom - size.width / 2,
            y: centerInScroll.y / zoom - size.height / 2,
            width: size.width,
            height: size.height
        )
        let screenScale = view.window?.screen.scale ?? 2.0
        let renderScale = total * screenScale
        let hasPDF = snapshot.items.contains { $0.kind == .pdf && $0.visualBounds.intersects(rect) }

        renderQueue.async { [weak self] in
            // まずは軽い表示（PDFは画像で描く）。動かしている間はこれだけ
            let image = BoardRenderer.image(
                rect: rect,
                scale: renderScale,
                drawings: drawing,
                data: snapshot,
                images: imageSnapshot,
                board: boardSnapshot,
                fastPDF: true
            )
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loupe.imageView.image = image
                self.isRendering = false
                if self.needsRender {
                    self.needsRender = false
                    self.scheduleLoupeUpdate()
                } else if hasPDF && generation == self.loupeGeneration {
                    self.scheduleFineLoupe(
                        rect: rect,
                        scale: renderScale,
                        drawing: drawing,
                        data: snapshot,
                        images: imageSnapshot,
                        board: boardSnapshot,
                        generation: generation
                    )
                }
            }
        }
    }

    /// 動きが止まってから、PDFを線データのままくっきり描き直す
    private func scheduleFineLoupe(
        rect: CGRect,
        scale: CGFloat,
        drawing: [UUID: PKDrawing],
        data: BoardData,
        images: [String: UIImage],
        board: UUID?,
        generation: Int
    ) {
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, generation == self.loupeGeneration else { return }
            self.fineQueue.async { [weak self] in
                let image = BoardRenderer.image(
                    rect: rect,
                    scale: scale,
                    drawings: drawing,
                    data: data,
                    images: images,
                    board: board,
                    fastPDF: false
                )
                DispatchQueue.main.async {
                    guard let self = self, generation == self.loupeGeneration else { return }
                    self.loupe.imageView.image = image
                }
            }
        }
        fineWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // MARK: PKCanvasViewDelegate / UIScrollViewDelegate

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        scheduleLoupeUpdate()
        scheduleSave()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scheduleLoupeUpdate()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        applyZoom()
        scheduleLoupeUpdate()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        applyZoom()
        refreshItemScales()
    }
}

// MARK: - 拡大窓（長方形の虫眼鏡）

final class LoupeView: UIView {

    let imageView = UIImageView()
    var onFrameChange: (() -> Void)?

    private let handle = UIImageView(
        image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
    )
    private var movePan: UIPanGestureRecognizer!
    private var resizePan: UIPanGestureRecognizer!
    private var startFrame = CGRect.zero
    private let minSize = CGSize(width: 120, height: 80)
    private let handleSize: CGFloat = 44

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    private func setup() {
        backgroundColor = .white
        layer.cornerRadius = 6
        layer.borderWidth = 2
        layer.borderColor = UIColor.systemBlue.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)

        imageView.frame = bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 6
        imageView.backgroundColor = .white
        addSubview(imageView)

        handle.frame = CGRect(
            x: bounds.width - handleSize,
            y: bounds.height - handleSize,
            width: handleSize,
            height: handleSize
        )
        handle.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin]
        handle.contentMode = .center
        handle.tintColor = .systemBlue
        handle.backgroundColor = UIColor.white.withAlphaComponent(0.85)
        handle.layer.cornerRadius = 6
        handle.isUserInteractionEnabled = true
        addSubview(handle)

        // 窓の中をドラッグ → 窓を移動
        movePan = UIPanGestureRecognizer(target: self, action: #selector(handleMove(_:)))
        addGestureRecognizer(movePan)

        // 右下のつまみをドラッグ → 窓の大きさを変更
        resizePan = UIPanGestureRecognizer(target: self, action: #selector(handleResize(_:)))
        handle.addGestureRecognizer(resizePan)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === movePan {
            return !handle.frame.contains(gestureRecognizer.location(in: self))
        }
        return true
    }

    @objc private func handleMove(_ g: UIPanGestureRecognizer) {
        guard let sv = superview else { return }
        if g.state == .began {
            startFrame = frame
        }
        let t = g.translation(in: sv)
        var f = startFrame.offsetBy(dx: t.x, dy: t.y)
        f.origin.x = min(max(f.origin.x, 0), max(0, sv.bounds.width - f.width))
        f.origin.y = min(max(f.origin.y, 0), max(0, sv.bounds.height - f.height))
        frame = f
        onFrameChange?()
    }

    @objc private func handleResize(_ g: UIPanGestureRecognizer) {
        guard let sv = superview else { return }
        if g.state == .began {
            startFrame = frame
        }
        let t = g.translation(in: sv)
        var f = startFrame
        let maxW = max(minSize.width, sv.bounds.width - f.minX)
        let maxH = max(minSize.height, sv.bounds.height - f.minY)
        f.size.width = min(max(startFrame.width + t.x, minSize.width), maxW)
        f.size.height = min(max(startFrame.height + t.y, minSize.height), maxH)
        frame = f
        onFrameChange?()
    }

    /// 画面回転などで窓がはみ出したら、画面内に戻す
    func clampToSuperview() {
        guard let sv = superview, frame.width > 0 else { return }
        var f = frame
        f.size.width = min(f.width, sv.bounds.width)
        f.size.height = min(f.height, sv.bounds.height)
        f.origin.x = min(max(f.origin.x, 0), max(0, sv.bounds.width - f.width))
        f.origin.y = min(max(f.origin.y, 0), max(0, sv.bounds.height - f.height))
        if f != frame {
            frame = f
        }
    }
}
