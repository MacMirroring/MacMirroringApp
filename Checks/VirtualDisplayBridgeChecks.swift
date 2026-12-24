import Foundation

// Only looks the private classes up. Never creates a display.
precondition(MMVirtualDisplay.isSupported(), "CGVirtualDisplay classes missing")
print("VirtualDisplayBridgeChecks passed")
