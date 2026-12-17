import Foundation
import XCTest
@testable import XDRemuxKit

final class PhotoDetailsTextTests: XCTestCase {
    private func details(_ json: String) throws -> PhotoDetails {
        try JSONDecoder().decode(PhotoDetails.self, from: Data(json.utf8))
    }

    /// MIX Flip 2 HEIC: `xiaomi.makerNote` is `{length}` only. Requiring `name`
    /// used to fail the whole photo-details decode.
    func testXiaomiMakerNoteWithoutNameStillDecodes() throws {
        let json = """
        {"success":true,"make":"Xiaomi","model":"MIX Flip 2","xiaomi":{
          "makerNote":{"length":88},
          "user":true,
          "madrid":{"width":3072,"height":4096,"location":false,"time":true,"dark":false},
          "entries":[{"name":"MakerNote","length":88}]
        }}
        """
        let details = try details(json)
        XCTAssertEqual(details.xiaomi?.makerNote?.length, 88)
        XCTAssertEqual(details.privateVendorBlocks.map(\.brand), ["xiaomi"])
        XCTAssertEqual(details.privateVendorBlocks.first?.title, "小米私有数据")
        let rows = details.privateVendorBlocks.first?.rows ?? []
        XCTAssertEqual(rows.map(\.label), ["madrid_image", "madrid 开关", "User", "MakerNote"])
        XCTAssertEqual(rows.first { $0.label == "MakerNote" }?.value, "88 B")
    }

    func testOppoTailBecomesOneVendorBlock() throws {
        let json = """
        {"success":true,"oppo":{
          "device":"OPPO Find X8 Ultra",
          "entries":[
            {"name":"src.image","length":2223272},
            {"name":"filter.info","length":140},
            {"name":"private.emptyspace","length":4}
          ],
          "filter":{"colorTemperature":6119,"enabled":true,"intensity":100,"lut":"fuji_cc.bin",
            "luxIndex":289.6,"mirrored":true,"saturation":1,"softLight":true,"sourceOrientation":270,"version":4},
          "portrait":{"camera":"front","depthHeight":616,"depthWidth":820,"fNumber":4.5,"faceCount":1,"mirrored":true},
          "sourceImage":{"height":2464,"width":3280},
          "watermark":{"kind":"frame","margins":{"bottom":1082,"left":136,"right":136,"top":1082},
            "picture":{"height":6560,"width":4928,"x":136,"y":1082},"style":"hassel_style_master_mode_1"}
        }}
        """
        let details = try details(json)
        XCTAssertEqual(details.privateVendorBlocks.map(\.brand), ["oppo"])
        XCTAssertEqual(details.privateVendorBlocks.first?.title, "OPPO 私有数据")
        let rows = Dictionary(uniqueKeysWithValues: (details.privateVendorBlocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertEqual(rows["水印机型"], "OPPO Find X8 Ultra")
        XCTAssertEqual(rows["水印"], "烘焙边框")
        XCTAssertEqual(rows["水印样式"], "hassel_style_master_mode_1")
        XCTAssertEqual(rows["边框内画面"], "4928 × 6560，边框 左 136 上 1082 右 136 下 1082")
        XCTAssertEqual(rows["滤镜"], "fuji_cc.bin，强度 100，柔光")
        XCTAssertEqual(rows["拍摄时的光线"], "色温 6119，照度指数 289.6")
        XCTAssertEqual(rows["原图方向"], "270°，成片左右镜像")
        XCTAssertEqual(rows["滤镜数据版本"], "4.0")
        XCTAssertEqual(rows["人像景深"], "前置 820 × 616，虚化光圈 f/4.5，1 张人脸，成片左右镜像")
        XCTAssertEqual(rows["未处理原图"], "3280 × 2464")
        XCTAssertEqual(rows["尾部条目"], "3 项，共 2.12 MB")
        XCTAssertEqual(rows["条目清单"], "src.image (2.12 MB)\nfilter.info (140 B)\nprivate.emptyspace (4 B)")
        XCTAssertTrue(try self.details(#"{"success":true}"#).privateVendorBlocks.isEmpty)
    }

    func testGalleryWtmkDisplaysCurrentEditAndKeepsCaptureBaseline() throws {
        let json = """
        {"success":true,"oppo":{
          "filter":{"enabled":true,"intensity":52,"lut":"qing_tou.bin","palette":true,
            "saturation":2,"softLight":false,"tone":100,"version":5.1},
          "galleryEdit":{
            "footerTag":"wtmk","effectName":"FilterEffect","effectVersion":0.1,
            "strength":0.97,"paletteAlgoUsed":true,"portraitMaskUsed":false,"lutType":1,
            "saveOption":{"qualityValue":97,"sizeGradeValue":100,"customLongSide":0},
            "current":{"enabled":true,"intensity":97,"lut":"qing_tou.bin","palette":true,
              "saturation":2,"softLight":false,"tone":100,"version":5.1}
          }
        }}
        """
        let blocks = try details(json).privateVendorBlocks
        let rows = Dictionary(uniqueKeysWithValues: (blocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertEqual(rows["滤镜"], "qing_tou.bin，强度 97，调色盘")
        XCTAssertEqual(rows["拍摄基线"], "qing_tou.bin，强度 52，调色盘")
        XCTAssertEqual(rows["滤镜数据版本"], "5.1")
    }

    func testMalformedGalleryProjectDoesNotPresentBaselineAsCurrent() throws {
        let json = """
        {"success":true,"oppo":{
          "filter":{"enabled":true,"intensity":52,"lut":"qing_tou.bin","palette":true},
          "galleryEdit":{"footerTag":"wtmk","error":"edit.project.config is not valid JSON"}
        }}
        """
        let blocks = try details(json).privateVendorBlocks
        let rows = Dictionary(uniqueKeysWithValues: (blocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertNil(rows["滤镜"])
        XCTAssertEqual(rows["图库当前滤镜"], "工程数据不可读，当前滤镜未知")
        XCTAssertEqual(rows["拍摄基线"], "qing_tou.bin，强度 52，调色盘")
    }

    func testGalleryCurrentWithoutStyleDoesNotBorrowBaselineStyle() throws {
        let json = """
        {"success":true,"oppo":{
          "filter":{"enabled":true,"intensity":52,"lut":"qing_tou.bin","palette":true},
          "galleryEdit":{"footerTag":"wtmk","current":{"palette":true,"version":5.1}}
        }}
        """
        let blocks = try details(json).privateVendorBlocks
        let rows = Dictionary(uniqueKeysWithValues: (blocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertEqual(rows["滤镜"], "未记录名称，调色盘")
        XCTAssertEqual(rows["拍摄基线"], "qing_tou.bin，强度 52，调色盘")
    }

    func testStandardStyleReadsAsStandardNotOff() throws {
        // Camera 标准 with the palette on (filterEnable 0), and Gallery's
        // "default" command, which Rust reports as enabled: false.
        let camera = #"{"success":true,"oppo":{"filter":{"enabled":false,"intensity":100,"palette":true,"tone":100}}}"#
        let cameraRows = Dictionary(uniqueKeysWithValues: (try details(camera).privateVendorBlocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertEqual(cameraRows["滤镜"], "标准，调色盘")
        let gallery = """
        {"success":true,"oppo":{
          "filter":{"enabled":true,"intensity":52,"lut":"qing_tou.bin","palette":true},
          "galleryEdit":{"footerTag":"wtmk","current":{"enabled":false,"palette":true,"softLight":true,"softLightLevel":"medium","tone":100}}
        }}
        """
        let galleryRows = Dictionary(uniqueKeysWithValues: (try details(gallery).privateVendorBlocks.first?.rows ?? []).map { ($0.label, $0.value) })
        XCTAssertEqual(galleryRows["滤镜"], "标准，柔光（中），调色盘")
    }

    func testMegapixelsRoundsByMagnitude() throws {
        XCTAssertEqual(try details(#"{"success":true,"width":8192,"height":7168}"#).megapixelsText, "59 MP")
        XCTAssertEqual(try details(#"{"success":true,"width":3244,"height":5444}"#).megapixelsText, "18 MP")
        XCTAssertEqual(try details(#"{"success":true,"width":1920,"height":1080}"#).megapixelsText, "2.1 MP")
        XCTAssertNil(try details(#"{"success":true,"width":0,"height":1080}"#).megapixelsText)
        XCTAssertNil(try details(#"{"success":true}"#).megapixelsText)
    }

    func testProgressFractionIsBandedByStage() {
        func f(_ stage: UInt32, _ cur: UInt32 = 0, _ total: UInt32 = 0) -> Double {
            ConversionProgress(stage: stage, current: cur, total: total).fraction
        }
        XCTAssertEqual(f(0), 0)
        XCTAssertLessThan(f(1), f(2))
        XCTAssertLessThan(f(2), f(3, 0, 48))
        XCTAssertLessThan(f(3, 0, 48), f(3, 24, 48))
        XCTAssertLessThan(f(3, 48, 48), f(4))
        XCTAssertLessThan(f(4), 1)
        XCTAssertEqual(ConversionProgress.Phase(fraction: f(1)), .extract)
        XCTAssertEqual(ConversionProgress.Phase(fraction: f(2)), .decode)
        XCTAssertEqual(ConversionProgress.Phase(fraction: f(3, 10, 48)), .encode)
        XCTAssertEqual(ConversionProgress.Phase(fraction: f(4)), .assemble)
    }
}
