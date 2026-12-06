import AVFoundation
import Flutter
import UIKit
import UserNotifications
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let speechSynthesizer = AVSpeechSynthesizer()
  private var ttsChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    // Фоновый изолят планировщика — отдельный FlutterEngine: path_provider,
    // shared_preferences и secure storage нужны ему так же, как основному,
    // поэтому регистрируем плагины вручную.
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // Приложение использует UIScene: плагины регистрируются после возврата из
    // didFinishLaunching, поэтому обработчики BGTaskScheduler (фоновый
    // планировщик) нужно перерегистрировать здесь вручную.
    WorkmanagerPlugin.registerLaunchHandlers()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Голосовой пульт озвучивает ответы системным синтезатором. Отдельный
    // канал не зависит от плагинов и работает до первого кадра.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ProbablyWorksTTS") {
      let channel = FlutterMethodChannel(
        name: "probably_works/tts",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(nil)
          return
        }
        switch call.method {
        case "speak":
          let arguments = call.arguments as? [String: Any]
          let text = arguments?["text"] as? String ?? ""
          let locale = arguments?["locale"] as? String
          if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.speechSynthesizer.stopSpeaking(at: .immediate)
            let utterance = AVSpeechUtterance(string: text)
            if let locale = locale {
              utterance.voice = AVSpeechSynthesisVoice(language: locale)
            }
            self.speechSynthesizer.speak(utterance)
          }
          result(nil)
        case "stop":
          self.speechSynthesizer.stopSpeaking(at: .immediate)
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      ttsChannel = channel
    }
  }
}
