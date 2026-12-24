import Foundation
/// Standalone input-event checks use a captured event sink and no app log file.
/// Include this file only in command-line checks, never in the application target.
enum HostLog { static func write(_ text: String) {} }
