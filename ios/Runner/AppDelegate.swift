import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate,
  UIDocumentPickerDelegate
{
  private var pendingExportResult: FlutterResult?
  private var pendingModelResult: FlutterResult?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "EyeCueAppChannels") else {
      return
    }
    let messenger = registrar.messenger()

    FlutterMethodChannel(name: "eyecue/build_info", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        guard call.method == "getBuildInfo" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let info = Bundle.main.infoDictionary ?? [:]
        result([
          "versionName": info["CFBundleShortVersionString"] as? String ?? "",
          "versionCode": info["CFBundleVersion"] as? String ?? "",
          "platform": "ios",
          "bundleId": Bundle.main.bundleIdentifier ?? "",
        ])
      }

    FlutterMethodChannel(name: "eyecue/document_export", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "saveDocument" else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.exportDocument(call: call, result: result)
      }

    FlutterMethodChannel(name: "eyecue/model_picker", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "pickTflite" else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.pickModel(result: result)
      }
  }

  private func pickModel(result: @escaping FlutterResult) {
    guard pendingModelResult == nil, pendingExportResult == nil else {
      result(FlutterError(code: "picker_in_progress", message: "Another document picker is open.", details: nil))
      return
    }
    guard let presenter = topViewController() else {
      result(FlutterError(code: "presentation_unavailable", message: "The document picker could not be presented.", details: nil))
      return
    }
    pendingModelResult = result
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
    } else {
      picker = UIDocumentPickerViewController(documentTypes: ["public.data"], in: .import)
    }
    picker.delegate = self
    picker.allowsMultipleSelection = false
    picker.shouldShowFileExtensions = true
    presenter.present(picker, animated: true)
  }

  private func exportDocument(call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let arguments = call.arguments as? [String: Any],
      let sourcePath = arguments["sourcePath"] as? String,
      !sourcePath.isEmpty
    else {
      result(FlutterError(code: "invalid_arguments", message: "A local sourcePath is required.", details: nil))
      return
    }

    let sourceURL = URL(fileURLWithPath: sourcePath)
    guard FileManager.default.fileExists(atPath: sourceURL.path) else {
      result(FlutterError(code: "file_not_found", message: "The staged export file is unavailable.", details: nil))
      return
    }
    guard pendingExportResult == nil, pendingModelResult == nil else {
      result(FlutterError(code: "export_in_progress", message: "Another document export is already open.", details: nil))
      return
    }
    guard let presenter = topViewController() else {
      result(FlutterError(code: "presentation_unavailable", message: "The document picker could not be presented.", details: nil))
      return
    }

    pendingExportResult = result
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forExporting: [sourceURL], asCopy: true)
    } else {
      picker = UIDocumentPickerViewController(url: sourceURL, in: .exportToService)
    }
    picker.delegate = self
    picker.shouldShowFileExtensions = true
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    if let result = pendingModelResult {
      pendingModelResult = nil
      guard let source = urls.first else { result(nil); return }
      let accessed = source.startAccessingSecurityScopedResource()
      defer { if accessed { source.stopAccessingSecurityScopedResource() } }
      do {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= 40 * 1024 * 1024 else {
          result(FlutterError(code: "model_too_large", message: "The model exceeds 40 MB.", details: nil))
          return
        }
        let destination = FileManager.default.temporaryDirectory
          .appendingPathComponent(UUID().uuidString).appendingPathExtension("tflite")
        try FileManager.default.copyItem(at: source, to: destination)
        result(destination.path)
      } catch {
        result(FlutterError(code: "model_copy_failed", message: "The selected model could not be read.", details: nil))
      }
      return
    }
    let result = pendingExportResult
    pendingExportResult = nil
    result?(urls.first?.path)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    if let result = pendingModelResult {
      pendingModelResult = nil
      result(nil)
      return
    }
    let result = pendingExportResult
    pendingExportResult = nil
    result?(nil)
  }

  private func topViewController() -> UIViewController? {
    let sceneWindow = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first(where: { $0.activationState == .foregroundActive })?
      .windows.first(where: \.isKeyWindow)
    var current = sceneWindow?.rootViewController ?? window?.rootViewController
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }
}
