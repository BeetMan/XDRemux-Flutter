import Foundation
import ImageIO

#if os(iOS)
import Flutter
import UIKit
private typealias PreviewImage = UIImage
private typealias PreviewView = UIImageView

private final class PhotoPlatformView: NSObject, FlutterPlatformView {
  let imageView = UIImageView()
  func view() -> UIView { imageView }
}
#else
import AppKit
import FlutterMacOS
private typealias PreviewImage = CGImage

private final class PreviewView: NSImageView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif

/// A native image stays in the display's dynamic range while Flutter owns
/// selection, zoom, gestures and the surrounding controls.
final class NativePhotoPreview: NSObject, FlutterPlatformViewFactory {
  private static let name = "xdremux/photo-preview"
  private let decoder = DispatchQueue(label: "xdremux.preview", qos: .userInitiated)
  private var nextID = 0
  private var photos: [Int: Photo] = [:]

  static func register(with registrar: FlutterPluginRegistrar) {
    let factory = NativePhotoPreview()
    registrar.register(factory, withId: name)
    #if os(iOS)
    let messenger = registrar.messenger()
    #else
    let messenger = registrar.messenger
    #endif
    FlutterMethodChannel(name: name, binaryMessenger: messenger)
      .setMethodCallHandler(factory.handle)
  }

  private final class Photo {
    let image: PreviewImage
    let base: PreviewImage?
    let hasGainMap: Bool
    let views = NSHashTable<PreviewView>.weakObjects()
    var comparing = false

    init(_ image: PreviewImage, base: PreviewImage?, hasGainMap: Bool) {
      self.image = image
      self.base = base
      self.hasGainMap = hasGainMap
    }

    var size: CGSize {
      #if os(iOS)
      return image.size
      #else
      return CGSize(width: image.width, height: image.height)
      #endif
    }

    func show(in view: PreviewView) {
      let current = comparing ? base ?? image : image
      #if os(iOS)
      if #available(iOS 17, *) {
        view.preferredImageDynamicRange = base != nil && !comparing ? .high : .standard
      }
      view.image = current
      #else
      view.preferredImageDynamicRange = base != nil && !comparing ? .high : .standard
      view.image = NSImage(cgImage: current, size: size)
      #endif
    }
  }

  private static func decode(_ url: URL, limit: Int, displayHDR: Bool) -> Photo? {
    guard let source = CGImageSourceCreateWithURL(
      url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary
    ) else { return nil }
    var types = [kCGImageAuxiliaryDataTypeHDRGainMap]
    if #available(iOS 18, macOS 15, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
    let gainMap = types.contains {
      CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil
    }
    #if os(iOS)
    guard #available(iOS 17, *) else { return nil }
    func read(hdr: Bool) -> UIImage? {
      var config = UIImageReader.Configuration()
      config.prefersHighDynamicRange = hdr
      config.preferredThumbnailSize = CGSize(width: limit, height: limit)
      config.preparesImagesForDisplay = true
      return UIImageReader(configuration: config).image(contentsOf: url)
    }
    #else
    func read(hdr: Bool) -> CGImage? {
      let options: [CFString: Any] = [
        kCGImageSourceDecodeRequest: hdr ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR,
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: limit,
      ]
      return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    #endif
    guard let base = read(hdr: false) else { return nil }
    if displayHDR, gainMap, let high = read(hdr: true) {
      #if os(iOS)
      let expanded = high.isHighDynamicRange
      #else
      let expanded = high.contentHeadroom > 1
      #endif
      if expanded { return Photo(high, base: base, hasGainMap: true) }
    }
    return Photo(base, base: nil, hasGainMap: gainMap)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "prepare":
      guard let path = args?["path"] as? String,
            let limit = args?["maxPixelSize"] as? Int else { return result(nil) }
      #if os(iOS)
      guard #available(iOS 17, *) else { return result(nil) }
      let displayHDR = UIScreen.main.potentialEDRHeadroom > 1
      #else
      let displayHDR = (NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
      #endif
      decoder.async {
        let photo = Self.decode(URL(fileURLWithPath: path), limit: limit, displayHDR: displayHDR)
        DispatchQueue.main.async {
          guard let photo else { return result(nil) }
          self.nextID += 1
          self.photos[self.nextID] = photo
          result([
            "id": self.nextID, "width": Int(photo.size.width), "height": Int(photo.size.height),
            "hasGainMap": photo.hasGainMap,
            "displayHdr": displayHDR && (!photo.hasGainMap || photo.base != nil),
          ])
        }
      }
    case "compare":
      if let id = args?["id"] as? Int, let photo = photos[id] {
        photo.comparing = args?["sdr"] as? Bool == true
        photo.views.allObjects.forEach(photo.show)
      }
      result(nil)
    case "release":
      if let id = call.arguments as? Int { photos.removeValue(forKey: id) }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func bind(_ view: PreviewView, to args: Any?) {
    guard let id = args as? Int, let photo = photos[id] else { return }
    photo.views.add(view)
    photo.show(in: view)
  }

  #if os(iOS)
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    let platform = PhotoPlatformView()
    platform.imageView.frame = frame
    platform.imageView.contentMode = .scaleAspectFit
    bind(platform.imageView, to: args)
    return platform
  }
  #else
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let view = PreviewView()
    view.imageScaling = .scaleProportionallyUpOrDown
    bind(view, to: args)
    return view
  }
  #endif
}
