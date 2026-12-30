import Foundation
import ZIPFoundation

enum TestEPUBFactory {
    static let minimalPNG = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
        0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    ])

    static func makeTempDirectory(prefix: String = "magpie-tests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeSampleEPUB3(in directory: URL, filename: String = "sample.epub") throws -> URL {
        let url = directory.appendingPathComponent(filename)
        try writeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:identifier id="uid">urn:uuid:12345678</dc:identifier>
                    <dc:title>Magpie Tales</dc:title>
                    <dc:creator>Ada Reader</dc:creator>
                    <dc:language>zh-CN</dc:language>
                  </metadata>
                  <manifest>
                    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="cover" href="images/cover.png" media-type="image/png" properties="cover-image"/>
                    <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/nav.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                  <body>
                    <nav epub:type="toc">
                      <ol>
                        <li><a href="text/ch1.xhtml">第一章 清晨</a></li>
                        <li><a href="text/ch2.xhtml">Chapter Two</a></li>
                      </ol>
                    </nav>
                  </body>
                </html>
                """.utf8), .deflate),
            ("OEBPS/images/cover.png", minimalPNG, .none),
            ("OEBPS/text/ch1.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <head><title>Ignored Head Title</title><style>p { color: black; }</style></head>
                  <body>
                    <h1>第一章 清晨</h1>
                    <p>阳光照进房间。窗外的喜鹊叫了两声！</p>
                    <p>She opened the book and started reading.</p>
                  </body>
                </html>
                """.utf8), .deflate),
            ("OEBPS/text/ch2.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body>
                    <h1>Chapter Two</h1>
                    <p>Dr. Smith checked the clock. It was 3.14 seconds past noon.</p>
                  </body>
                </html>
                """.utf8), .deflate),
        ])
        return url
    }

    static func makeMalformedEPUB2(in directory: URL, filename: String = "malformed.epub") throws -> URL {
        let url = directory.appendingPathComponent(filename)
        try writeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="2.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Legacy Book</dc:title>
                    <dc:creator>Legacy Author</dc:creator>
                    <meta name="cover" content="cover-img"/>
                  </metadata>
                  <manifest>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="cover-img" href="cover.png" media-type="image/png"/>
                    <item id="c1" href="chapter1.html" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx">
                    <itemref idref="c1"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("toc.ncx", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
                  <navMap>
                    <navPoint id="np1" playOrder="1">
                      <navLabel><text>Old Chapter 1</text></navLabel>
                      <content src="chapter1.html#top"/>
                    </navPoint>
                  </navMap>
                </ncx>
                """.utf8), .deflate),
            ("cover.png", minimalPNG, .none),
            // Intentionally invalid XML: unclosed <br>, <img>, and &nbsp;
            ("chapter1.html", Data("""
                <html>
                  <head><title>Skip</title></head>
                  <body>
                    <h2>Heading&nbsp;One</h2>
                    <p>First line<br>after break &amp; entity.</p>
                    <div><img src="cover.png"><p>Nested paragraph &ldquo;quoted&rdquo;.</p></div>
                  </body>
                </html>
                """.utf8), .deflate),
        ])
        return url
    }

    static func makeCoverFirstAndEdgeCaseEPUB(in directory: URL, filename: String = "edge.epub") throws -> URL {
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let gbHTML = "<html><head><meta charset=\"gb18030\"/></head><body><p>这是中文编码测试。</body></html>"
        let gbData = gbHTML.data(using: gb18030) ?? Data()

        let url = directory.appendingPathComponent(filename)
        try writeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Edge Case Book</dc:title>
                    <dc:creator>Edge Author</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="dup" href="cover.xhtml" media-type="application/xhtml+xml"/>
                    <item id="dup" href="unused.xhtml" media-type="application/xhtml+xml"/>
                    <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
                    <item id="ch1" href="ch1.html" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="ch2.html" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="dup"/>
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/cover.png", minimalPNG, .none),
            ("OEBPS/cover.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <head><title>Cover</title></head>
                  <body><div><svg><image href="cover.png"/></svg></div></body>
                </html>
                """.utf8), .deflate),
            ("OEBPS/ch1.html", Data("""
                <html>
                  <head><title>Ignored</title><script>var x = 1;</script></head>
                  <body>
                    Direct body prose&emsp;before section.
                    <section>Section text with <ruby>汉字<rt>hànzì</rt></ruby>.</section>
                    <p>Unclosed paragraph one
                    <p>Unclosed paragraph two
                    <table><tr><td>Table cell text</td></tr></table>
                  </body>
                </html>
                """.utf8), .deflate),
            ("OEBPS/ch2.html", gbData, .deflate),
        ])
        return url
    }

    static func makeNestedNCXEPUB2(in directory: URL, filename: String = "nested-ncx.epub") throws -> URL {
        let url = directory.appendingPathComponent(filename)
        try writeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="2.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Nested NCX Book</dc:title>
                    <dc:creator>Test Author</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="p1" href="part1.html" media-type="application/xhtml+xml"/>
                    <item id="c1" href="ch1.html" media-type="application/xhtml+xml"/>
                    <item id="c2" href="ch2.html" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx">
                    <itemref idref="p1"/>
                    <itemref idref="c1"/>
                    <itemref idref="c2"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/toc.ncx", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
                  <navMap>
                    <navPoint id="np1" playOrder="1">
                      <navLabel><text>Part I</text></navLabel>
                      <content src="part1.html#top"/>
                      <navPoint id="np2" playOrder="2">
                        <navLabel><text>Chapter 1</text></navLabel>
                        <content src="ch1.html"/>
                      </navPoint>
                      <navPoint id="np3" playOrder="3">
                        <navLabel><text>Chapter 2</text></navLabel>
                        <content src="ch2.html"/>
                      </navPoint>
                    </navPoint>
                  </navMap>
                </ncx>
                """.utf8), .deflate),
            ("OEBPS/part1.html", Data("<html><body><h1>Part I</h1></body></html>".utf8), .deflate),
            ("OEBPS/ch1.html", Data("<html><body><p>First chapter.</p></body></html>".utf8), .deflate),
            ("OEBPS/ch2.html", Data("<html><body><p>Second chapter.</p></body></html>".utf8), .deflate),
        ])
        return url
    }

    static func makeInlineAndSVGImageEPUB(in directory: URL, filename: String = "images.epub") throws -> URL {
        let corruptJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46]) + Data(repeating: 0, count: 64)
        let url = directory.appendingPathComponent(filename)
        try writeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Illustrated Book</dc:title>
                    <dc:creator>Image Author</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="c0" href="text/svgpage.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c1" href="text/mixed.xhtml" media-type="application/xhtml+xml"/>
                    <item id="img1" href="images/good.png" media-type="image/png"/>
                    <item id="img2" href="images/bad.jpg" media-type="image/jpeg"/>
                  </manifest>
                  <spine>
                    <itemref idref="c0"/>
                    <itemref idref="c1"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/images/good.png", minimalPNG, .none),
            ("OEBPS/images/bad.jpg", corruptJPEG, .none),
            ("OEBPS/text/svgpage.xhtml", Data("""
                <html><body><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="../images/good.png"/></svg></body></html>
                """.utf8), .deflate),
            ("OEBPS/text/mixed.xhtml", Data("""
                <html><body>
                  <h1>Title</h1>
                  <p>Before image.</p>
                  <p><img src="../images/good.png" alt="Sample diagram"/></p>
                  <p><img src="../images/bad.jpg" alt="Broken"/></p>
                  <p><img src="../images/missing.png" alt="Missing"/></p>
                  <p>After image.</p>
                </body></html>
                """.utf8), .deflate),
        ])
        return url
    }

    private static func writeArchive(
        at url: URL,
        entries: [(String, Data, CompressionMethod)]
    ) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data, method) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: method
            ) { position, size in
                let start = Int(position)
                let end = min(start + size, data.count)
                return data.subdata(in: start..<end)
            }
        }
    }
}
