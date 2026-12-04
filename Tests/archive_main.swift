
// ---- ここから自動テスト用の本体（アプリには入らない） ----
// ContentView.swift の BEGIN-ARCHIVE〜END-ARCHIVE を取り出した後ろに、このファイルをつなげて実行する

func fail(_ message: String) -> Never {
    print("FAILED: " + message)
    exit(1)
}

// 1. ZIP を作って読み戻し、中身が一致するか
let original = [
    ArchiveFile(name: "meta.json", data: Data("{\"name\":\"テスト\"}".utf8)),
    ArchiveFile(name: "日本語の名前.txt", data: Data(repeating: 7, count: 100_000)),
    ArchiveFile(name: "empty.bin", data: Data())
]
let zip = ZipArchive.make(original)
do {
    try zip.write(to: URL(fileURLWithPath: "out.zip"))
} catch {
    fail("zip を書けない")
}
guard let back = ZipArchive.read(zip) else {
    fail("zip を読み戻せない")
}
if back.count != original.count {
    fail("ファイル数が合わない")
}
for (a, b) in zip2(original, back) {
    if a.name != b.name || a.data != b.data {
        fail("中身が一致しない: " + a.name)
    }
}

// 2. CRC の既知の値（"123456789" → CBF43926）
if ZipArchive.crc32(Data("123456789".utf8)) != 0xCBF43926 {
    fail("CRC の計算が違う")
}

// 3. 壊れたデータは nil になるか
if ZipArchive.read(Data("not a zip".utf8)) != nil {
    fail("壊れたデータを受け付けてしまう")
}

// 4. パワーポイント形式を作る
guard let a = FileManager.default.contents(atPath: "a.jpg"),
      let b = FileManager.default.contents(atPath: "b.jpg") else {
    fail("テスト画像が無い")
}
let pptx = PPTXBuilder.make([
    PPTXSlide(jpeg: a, width: 1600, height: 900),
    PPTXSlide(jpeg: b, width: 800, height: 1200)
])
do {
    try pptx.write(to: URL(fileURLWithPath: "out.pptx"))
} catch {
    fail("pptx を書けない")
}
print("swift side OK")

func zip2(_ x: [ArchiveFile], _ y: [ArchiveFile]) -> [(ArchiveFile, ArchiveFile)] {
    var result: [(ArchiveFile, ArchiveFile)] = []
    for i in 0..<min(x.count, y.count) {
        result.append((x[i], y[i]))
    }
    return result
}
