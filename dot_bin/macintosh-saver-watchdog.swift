import CoreGraphics
import Foundation

// macintosh-saver-watchdog
//
// Restarts Apple's "Macintosh" screen saver when its renderer is stuck on a
// plain green screen. A macOS bug, open since Sequoia:
// WallpaperMacintoshExtension stays alive and logs nothing, but stops
// drawing. While the screen saver runs, a stuck renderer uses no CPU at all;
// a working one uses about 10 %.
//
// loginwindow posts didstart even for idle starts without ScreenSaverEngine.
// Restart WallpaperAgent too, or it rejects the replacement renderer (4099).
// SIGUSR1 requests an immediate sample during a running saver. Use --debug
// to log skipped checks.

let checkDelay: TimeInterval = 10
let sample: TimeInterval = 5
let restartBackoff: TimeInterval = 600
let rendererName = "WallpaperMacintoshExtension"
let engineName = "ScreenSaverEngine"
let enginePath = "/System/Library/CoreServices/ScreenSaverEngine.app"

let debugMode = CommandLine.arguments.contains("--debug")

func log(_ msg: String) {
  let ts = ISO8601DateFormatter().string(from: Date())
  print("\(ts) \(msg)")
  fflush(stdout)
}
func debug(_ msg: String) { if debugMode { log("[debug] \(msg)") } }

// MARK: - System state

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = args
  let pipe = Pipe()
  p.standardOutput = pipe
  p.standardError = FileHandle.nullDevice
  do { try p.run() } catch { return (-1, "") }
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  p.waitUntilExit()
  return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func pid(of name: String) -> Int32? {
  run("/usr/bin/pgrep", ["-x", name]).output
    .split(separator: "\n").first.flatMap { Int32($0) }
}

/// The process's CPU time in centiseconds, from ps ([HH:]MM:SS.cc).
func cpuCentiseconds(_ pid: Int32) -> Int? {
  let t = run("/bin/ps", ["-o", "time=", "-p", String(pid)]).output
    .trimmingCharacters(in: .whitespacesAndNewlines)
  let parts = t.split(whereSeparator: { $0 == ":" || $0 == "." }).compactMap { Int($0) }
  switch parts.count {
  case 3: return (parts[0] * 60 + parts[1]) * 100 + parts[2]
  case 4: return ((parts[0] * 60 + parts[1]) * 60 + parts[2]) * 100 + parts[3]
  default: return nil
  }
}

// Shell.appex hosts multiple savers. Only handle a single global idle
// provider, since per-display or per-space settings can override it.
func macintoshSelected() -> Bool {
  let url = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
  guard let data = try? Data(contentsOf: url),
        let store = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
        (store["Displays"] as? [String: Any])?.isEmpty == true,
        (store["Spaces"] as? [String: Any])?.isEmpty == true,
        let global = store["AllSpacesAndDisplays"] as? [String: Any],
        global["Type"] as? String == "individual",
        let idle = global["Idle"] as? [String: Any],
        let content = idle["Content"] as? [String: Any],
        let choices = content["Choices"] as? [[String: Any]], choices.count == 1
  else { return false }
  return choices[0]["Provider"] as? String == "com.apple.wallpaper.choice.macintosh"
}

func stillIdle(since start: TimeInterval) -> Bool {
  guard let anyInput = CGEventType(rawValue: UInt32.max) else { return false }
  let elapsed = ProcessInfo.processInfo.systemUptime - start
  return CGDisplayIsAsleep(CGMainDisplayID()) == 0 &&
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) >= elapsed
}

func screenLocked() -> Bool {
  guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
  return session["CGSSessionScreenIsLocked"] as? Bool ?? false
}

// MARK: - Watchdog

var saverRunning = false
var generation = 0
var lastRestart = Date.distantPast

func scheduleCheck() {
  generation += 1
  let mine = generation
  DispatchQueue.main.asyncAfter(deadline: .now() + checkDelay) {
    guard mine == generation, saverRunning else { return }
    check()
  }
}

func check() {
  guard saverRunning, CGDisplayIsAsleep(CGMainDisplayID()) == 0, macintoshSelected() else {
    debug("no active Macintosh saver on an awake display")
    return
  }
  guard let renderer = pid(of: rendererName), let before = cpuCentiseconds(renderer) else {
    debug("renderer not running")
    return
  }
  let mine = generation
  let start = ProcessInfo.processInfo.systemUptime
  DispatchQueue.main.asyncAfter(deadline: .now() + sample) {
    guard mine == generation, saverRunning, stillIdle(since: start), macintoshSelected(),
          pid(of: rendererName) == renderer else {
      debug("state changed while sampling")
      return
    }
    guard let after = cpuCentiseconds(renderer) else {
      debug("renderer \(renderer) exited while sampling")
      return
    }
    let used = after - before
    if used != 0 {
      debug("renderer \(renderer) working (\(used)cs CPU in \(Int(sample))s)")
      return
    }
    if Date().timeIntervalSince(lastRestart) < restartBackoff {
      log("renderer \(renderer) stuck again, within backoff; leaving it")
      return
    }
    log("renderer \(renderer) stuck (\(used)cs CPU in \(Int(sample))s); restarting")
    restart(renderer: renderer, since: start)
  }
}

func terminate(_ process: Int32, _ name: String) -> Bool {
  guard kill(process, SIGTERM) == 0 else {
    log("cannot stop \(name): \(String(cString: strerror(errno)))")
    return false
  }
  return true
}

func restart(renderer: Int32, since start: TimeInterval) {
  guard let agent = pid(of: "WallpaperAgent") else {
    log("WallpaperAgent missing; skipping restart")
    return
  }
  let engine = pid(of: engineName)
  guard stillIdle(since: start),
        terminate(renderer, rendererName), terminate(agent, "WallpaperAgent") else { return }
  lastRestart = Date()
  guard let engine, terminate(engine, engineName), !screenLocked() else { return }

  // Stopping the manual engine can itself post didstop. Only reopen if
  // there was no new start, input, display sleep or lock in the meantime.
  let mine = generation
  DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
    guard mine == generation, !screenLocked(), macintoshSelected(),
          pid(of: engineName) == nil, stillIdle(since: start) else { return }
    let status = run("/usr/bin/open", ["-a", enginePath]).status
    if status != 0 { log("cannot reopen screen saver (open exited \(status))") }
  }
}

let center = DistributedNotificationCenter.default()
center.addObserver(
  forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main
) { _ in
  debug("screen saver started")
  saverRunning = true
  scheduleCheck()
}
center.addObserver(
  forName: Notification.Name("com.apple.screensaver.didstop"), object: nil, queue: .main
) { _ in
  debug("screen saver stopped")
  saverRunning = false
}

signal(SIGUSR1, SIG_IGN)
let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
usr1.setEventHandler {
  log("SIGUSR1: checking now")
  check()
}
usr1.resume()

log("started")
RunLoop.main.run()
