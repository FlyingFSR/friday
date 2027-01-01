import Foundation
import Testing
@testable import FridayMac

struct FridaySettingsHotkeyTests {
  @Test
  func settingsWithoutStoredHotkeyMigrateToRightCommand() throws {
    let data = Data("""
    {
      "defaultModel": "medium",
      "installedModels": ["medium"],
      "autoStart": false,
      "textCleanup": "smart",
      "pasteRestoreClipboard": true,
      "blockSecureInput": true,
      "retention": "none",
      "transcriptionLanguage": "auto"
    }
    """.utf8)

    let settings = try JSONDecoder().decode(FridaySettings.self, from: data)
    #expect(settings.pushToTalkKey == .rightCommand)
    #expect(settings.removeFillerWords == true)
    #expect(settings.hudPlacement == .bottomCenter)
  }

  @Test
  func selectedHotkeyPersistsUsingLegacyCompatibleSettingsKey() throws {
    var settings = FridaySettings.default
    settings.pushToTalkKey = .leftOption
    settings.removeFillerWords = false
    settings.hudPlacement = .nearCursor
    settings.selectedInputDeviceUID = "BuiltInMicrophoneDevice"

    let data = try JSONEncoder().encode(settings)
    let encoded = try #require(String(data: data, encoding: .utf8))
    let decoded = try JSONDecoder().decode(FridaySettings.self, from: data)

    #expect(encoded.contains("\"hotkey\":\"left_option\""))
    #expect(decoded.pushToTalkKey == .leftOption)
    #expect(decoded.removeFillerWords == false)
    #expect(decoded.hudPlacement == .nearCursor)
    #expect(decoded.selectedInputDeviceUID == "BuiltInMicrophoneDevice")
  }

  @Test
  func unknownHUDPlacementFallsBackToBottomCenter() throws {
    let data = Data("""
    {
      "defaultModel": "qwen3-asr-1.7b-8bit",
      "installedModels": ["qwen3-asr-1.7b-8bit"],
      "autoStart": false,
      "textCleanup": "smart",
      "pasteRestoreClipboard": true,
      "blockSecureInput": true,
      "retention": "none",
      "transcriptionLanguage": "auto",
      "hudPlacement": "future_unknown_mode"
    }
    """.utf8)

    let settings = try JSONDecoder().decode(FridaySettings.self, from: data)
    #expect(settings.hudPlacement == .bottomCenter)
  }
}
