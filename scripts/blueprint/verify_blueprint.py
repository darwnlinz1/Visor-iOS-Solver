#!/usr/bin/env python3
"""Static guard for the OpenVision v3.0 workflow (see PLAN.md).

Fails fast (seconds, any OS, no Xcode) when a change re-introduces one of the seven "lessons"
(audio deadlock, volume flapping, deaf glasses mic, TTS echo cut-off, truncated speech, missing
Photos access, lost follow-up context), breaks v2.1/v3.0 voice-only & stability invariants, or
leaves Swift files unregistered in project.pbxproj.

Usage:  python3 scripts/blueprint/verify_blueprint.py [--repo PATH]
Exit status 1 if any check fails. Warnings never fail the run.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from pathlib import Path

RESULTS: list[tuple[str, str, str]] = []


def ok(check_id: str, msg: str) -> None:
    RESULTS.append(("PASS", check_id, msg))


def fail(check_id: str, msg: str) -> None:
    RESULTS.append(("FAIL", check_id, msg))


def warn(check_id: str, msg: str) -> None:
    RESULTS.append(("WARN", check_id, msg))


def check(check_id: str, condition: bool, msg: str) -> None:
    (ok if condition else fail)(check_id, msg)


def strip_comments(swift: str) -> str:
    swift = re.sub(r"/\*.*?\*/", "", swift, flags=re.S)
    return re.sub(r"//[^\n]*", "", swift)


def function_body(swift: str, signature_regex: str) -> str | None:
    match = re.search(signature_regex, swift)
    if not match:
        return None
    start = swift.find("{", match.end())
    if start < 0:
        return None
    depth = 0
    for i in range(start, len(swift)):
        if swift[i] == "{":
            depth += 1
        elif swift[i] == "}":
            depth -= 1
            if depth == 0:
                return swift[start : i + 1]
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=Path(__file__).resolve().parents[2], type=Path)
    args = parser.parse_args()
    repo: Path = args.repo

    def read(rel: str) -> str:
        path = repo / rel
        if not path.exists():
            fail("files", f"missing {rel}")
            return ""
        return path.read_text(encoding="utf-8")

    vm = read("OpenVision/Views/VoiceAgent/VoiceAgentViewModel.swift")
    gemini = read("OpenVision/Services/GeminiLive/GeminiLiveService.swift")
    prompt_v2 = read("OpenVision/Services/Speech/PromptV2.swift")
    tts = read("OpenVision/Services/TTS/TTSService.swift")
    audio = read("OpenVision/Services/Audio/AudioSessionManager.swift")
    voice = read("OpenVision/Services/Voice/VoiceCommandService.swift")
    glasses = read("OpenVision/Managers/GlassesManager.swift")
    pbxproj = read("OpenVision.xcodeproj/project.pbxproj")

    # --- Project integrity (bidirectional pbxproj check)
    for folder in ("OpenVision", "OpenVisionTests"):
        for path in sorted((repo / folder).rglob("*.swift")):
            if f"path = {path.name};" not in pbxproj and f"/* {path.name} */" not in pbxproj:
                rel = path.relative_to(repo).as_posix()
                fail("project", f"{rel} is not in project.pbxproj "
                                f"(run `python3 scripts/pbxproj_files.py add {rel}`)")
    try:
        sys.dont_write_bytecode = True
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from pbxproj_files import Project

        listed = Project(pbxproj).swift_paths()
    except Exception as exc:
        fail("project", f"scripts/pbxproj_files.py cannot read project.pbxproj: {exc}")
        listed = []
    for rel in listed:
        if not (repo / rel).is_file() and not (repo / f"{rel}.example").is_file():
            fail("project", f"project.pbxproj lists {rel}, which does not exist "
                            f"(run `python3 scripts/pbxproj_files.py remove {rel}`)")
    if not any(r[0] == "FAIL" and r[1] == "project" for r in RESULTS):
        ok("project", f"every Swift source/test file is registered in project.pbxproj, and all {len(listed)} "
                      "Swift files it lists exist")

    # --- Lesson 1: one owner of the microphone tap (shared audio tap).
    allowed_taps = {
        "VoiceCommandService.swift": "owner of the shared mic tap",
        "SessionRecorder.swift": "fallback only when VoiceCommandService is not capturing",
        "AudioCaptureService.swift": "live-video capture, runs with the recognizer stopped",
    }
    offenders = []
    for path in (repo / "OpenVision").rglob("*.swift"):
        code = strip_comments(path.read_text(encoding="utf-8"))
        if re.search(r"(inputNode|input)\s*\.\s*installTap\s*\(\s*onBus", code) and path.name not in allowed_taps:
            offenders.append(str(path.relative_to(repo)))
    check("lesson1", not offenders,
          "mic input taps only in " + ", ".join(allowed_taps) + ("" if not offenders else f" — NEW TAP in {offenders}"))
    recorder = strip_comments(read("OpenVision/Services/Recording/SessionRecorder.swift"))
    check("lesson1", "appendMicAudio" in recorder and "isSharingVoiceCommandTap" in recorder,
          "SessionRecorder reuses VoiceCommandService's tap (appendMicAudio / isSharingVoiceCommandTap)")

    # --- Lesson 2: stable .playAndRecord/.default session for the glasses, no route ping-pong.
    glasses_audio = function_body(audio, r"func\s+configureForGlasses\s*\(") or ""
    glasses_code = strip_comments(glasses_audio)
    check("lesson2", ".playAndRecord" in glasses_code and "mode: .default" in glasses_code,
          "configureForGlasses uses .playAndRecord + mode .default")
    for option in (".mixWithOthers", ".allowBluetoothHFP", ".allowBluetoothA2DP", ".defaultToSpeaker"):
        check("lesson2", option in glasses_code, f"configureForGlasses keeps {option}")
    route = strip_comments(function_body(audio, r"func\s+handleAudioRouteChange\s*\(") or "")
    check("lesson2", route != "" and "setPreferredInput" not in route,
          "handleAudioRouteChange never calls setPreferredInput (recursive route-change loop)")

    # --- Lesson 3: the glasses mic + Vietnamese phonetic wake word.
    for phrase in ("ô kê vi dơn", "ok vi dơn", "vi dơn", "ok vision"):
        check("lesson3", f'"{phrase}"' in voice, f"wake word variant \"{phrase}\" present")
    check("lesson3", "findBluetoothHFPInput" in audio and "ray-ban" in audio.lower(),
          "Ray-Ban/Meta HFP input is preferred")

    # --- Lesson 4: no false barge-in from the temple speaker's echo.
    echo = re.search(r"ttsEchoSettleNanoseconds:\s*UInt64\s*=\s*([\d_]+)", vm)
    check("lesson4", bool(echo) and int(echo.group(1).replace("_", "")) >= 350_000_000,
          "echo settle delay >= 350 ms before the mic reopens")
    speak = strip_comments(function_body(vm, r"func\s+speakResponse\s*\(") or "")
    i_state, i_pause, i_speak = speak.find("agentState = .speaking"), speak.find("isBargeInPaused = true"), speak.find("ttsService.speak(")
    check("lesson4", -1 not in (i_state, i_pause, i_speak) and i_state < i_speak and i_pause < i_speak,
          "speakResponse sets .speaking + isBargeInPaused BEFORE queueing speech")
    partial = vm[vm.find("onPartialAnswer = {"):][:1800] if "onPartialAnswer = {" in vm else ""
    check("lesson4", "isBargeInPaused = true" in partial and partial.find("isBargeInPaused = true") < partial.find("startReadingWithRouteGuardian"),
          "streamed v2.1 speech pauses barge-in BEFORE queueing reading")

    # --- Lesson 5 (v2.1): voice-first answer format, spoken math before safety cleaning.
    check("lesson5", all(tag in prompt_v2 for tag in ("TYPE:", "Q1:", "L1:", "FINAL:")),
          "PromptV2 defines TYPE / Q1 / L1 / FINAL v2.1 contract")
    check("lesson5", "DISPLAY:" not in prompt_v2 and "shown on the phone screen" not in prompt_v2.lower(),
          "PromptV2 has no legacy DISPLAY channel or phone-screen reference")
    check("lesson5", "Never tell the user to look at the phone or at a screen" in prompt_v2,
          "PromptV2 forbids telling the wearer to look at a phone screen (D5)")
    check("lesson5", "under 250 characters" not in prompt_v2.lower(), "the old ultra-concise prompt is gone")
    check("lesson5", "static func cleanSpokenAudio" in tts and "cleanSpokenAudio(" in tts and "VietMathSpeech.render" in tts,
          "TTS runs VietMathSpeech before cleanSpokenAudio safety net (N4)")

    # --- Lesson 6: Camera Roll scanner (Meta/Ray-Ban albums only) + permissions.
    check("lesson6", "class RecentPhotoScanner" in vm and "PHPhotoLibraryChangeObserver" in vm,
          "RecentPhotoScanner observes the photo library")
    check("lesson6", len(re.findall(r"requestAuthorizationIfNeeded\(\)", strip_comments(vm))) >= 2,
          "Photos permission is actually requested")
    check("lesson6", "recentPhotoWindow: TimeInterval = 120" in vm, "120 s recent-photo window")
    check("lesson6", "requestImageDataAndOrientation" in vm, "the ORIGINAL full-resolution photo is loaded")
    try:
        plist = plistlib.loads((repo / "OpenVision/Resources/Info.plist").read_bytes())
        for key in ("NSPhotoLibraryUsageDescription", "NSMicrophoneUsageDescription",
                    "NSCameraUsageDescription", "NSBluetoothAlwaysUsageDescription",
                    "NSSpeechRecognitionUsageDescription"):
            check("lesson6", bool(plist.get(key)), f"Info.plist {key}")
    except Exception as exc:
        fail("lesson6", f"Info.plist unreadable: {exc}")

    # --- Lesson 7: follow-up context.
    check("lesson7", re.search(r"maxHistoryEntries\s*=\s*6\b", gemini) is not None, "6-entry conversation history")
    check("lesson7", "conversationHistory + [" in gemini, "history is sent with every request")

    # --- Workflow & v2.1/v3.0 removal of KaTeX/DISPLAY.
    send = strip_comments(function_body(vm, r"func\s+sendCommand\s*\(") or "")
    phrase_lists = [name for name in ("visualKeywords", "visualPhrases", "requiresAttachedPhoto") if name in vm]
    check("workflow", "sendRESTMessage(command" in send and not phrase_lists,
          "Gemini receives the wearer's words verbatim (no fixed phrase list)")
    check("workflow", not re.search(r"MLX|Kokoro|GemmaLocal|OpenClaw|AppleFoundation", read("project.yml")),
          "lean app: no on-device LLM / extra backends in the project")
    check("workflow", "language the user used" in prompt_v2, "answers in the language the wearer asked in")
    check("workflow", "streamGenerateContent" in gemini and "URLSession.shared" not in strip_comments(gemini),
          "streamed requests on a dedicated session (idle timeout, test-injectable)")
    check("workflow", "case .rateLimited" in gemini and "case .badKey" in gemini and "overallDeadline" in gemini,
          "retry policy by failure type with an overall deadline")
    check("workflow", "x-goog-api-key" in gemini and "?key=" not in strip_comments(gemini),
          "API key sent in the x-goog-api-key header, never in the URL")
    check("workflow", "captureToken" in gemini and "onCaptureRequested" in vm,
          "agent loop: the model can ask the app to take a photo")
    plist_text = read("OpenVision/Resources/Info.plist")
    project_text = read("project.yml")
    check("workflow", ".photo.capturePhoto(resolution:" in glasses
          and "addInputs(configuration:" in glasses and "MWDATInputs" in project_text
          and "acquireGlassesPhoto" in vm and "onCaptureButton" in vm
          and "NSLocalNetworkUsageDescription" in plist_text,
          "glasses photo goes straight to the app (DAT capture button + still), Camera Roll only as fallback")
    check("workflow",
          not (repo / "OpenVision/Views/Components/SolutionView.swift").exists()
          and not (repo / "OpenVision/Resources/SolutionRenderer").exists(),
          "legacy DISPLAY KaTeX SolutionView and SolutionRenderer bundle are removed (T4.4)")
    stale_display_refs = [
        str(p.relative_to(repo)) for p in (repo / "OpenVision").rglob("*.swift")
        if re.search(r"\b(SolutionWebView|latestSolution)\b", strip_comments(p.read_text(encoding="utf-8")))
    ]
    check("workflow", not stale_display_refs,
          "no SolutionWebView/latestSolution references remain in OpenVision/"
          + ("" if not stale_display_refs else f" — found in {stale_display_refs}"))

    # --- Camera on-demand guard (T7.9): startSessionAsync and wake word handler never wake camera.
    start_session = strip_comments(function_body(vm, r"func\s+startSessionAsync\s*\(") or "")
    wake_handler = vm[vm.find("onWakeWordDetected = {"):][:900] if "onWakeWordDetected = {" in vm else ""
    check("camera",
          "startStreaming" not in start_session and "captureFullResolutionPhoto" not in start_session
          and "startStreaming" not in wake_handler and "captureFullResolutionPhoto" not in wake_handler,
          "startSessionAsync and wake word handler never power on glasses camera (T7.9)")

    # --- v3.0 Ultra-Stability & Live Status Pipeline guards.
    check("stability",
          "func rebuildSynthesizer" in tts and "isAnswerLaneActive" in tts and "speakStatusCue" in tts,
          "TTSService supports self-healing rebuildSynthesizer and non-preempting status cue lane")
    check("stability",
          "mediaServicesWereResetNotification" in audio and "verifyAndPrepareOutputBeforeSpeaking" in audio
          and (repo / "OpenVision/Services/Audio/SessionBackgroundKeepAlive.swift").is_file(),
          "AudioRouteGuardian verifies real output, handles mediaServicesWereReset, and keeps background session alive")
    check("stability",
          "addDeviceStateListener" in glasses and "session.pause()" in glasses and "session.resume()" in glasses,
          "GlassesManager uses DAT 1.1.0 DeviceState telemetry and pause/resume")
    check("stability",
          "enum TurnStage" in read("OpenVision/Services/Speech/PipelineStatus.swift")
          and "PipelineStatusPolicy" in vm,
          "Live TurnStage/PipelineStatus progress announcements are wired")

    # --- Logging & redaction guard (T2.4).
    logged_files = [
        "OpenVision/Views/VoiceAgent/VoiceAgentViewModel.swift",
        "OpenVision/Services/GeminiLive/GeminiLiveService.swift",
        "OpenVision/Services/TTS/TTSService.swift",
        "OpenVision/Services/Voice/VoiceCommandService.swift",
        "OpenVision/Managers/GlassesManager.swift",
        "OpenVision/Services/Audio/AudioSessionManager.swift",
        "OpenVision/App/OpenVisionApp.swift",
    ]
    raw_loggers = []
    for rel in logged_files:
        code = strip_comments(read(rel))
        if re.search(r"\b(print|NSLog)\s*\(", code):
            raw_loggers.append(rel)
    check("logging", not raw_loggers,
          "all 7 core files route logs through AppLog (no raw print/NSLog)"
          + ("" if not raw_loggers else f" — found in {raw_loggers}"))
    check("logging", "key.prefix(6)" not in strip_comments(gemini),
          "GeminiLiveService never logs API key prefixes")

    # --- Security: no API key literals in source.
    key_patterns = re.compile(r"AIza[0-9A-Za-z_-]{30,}|AQ\.Ab[0-9A-Za-z_-]{20,}|QVEuQWI[A-Za-z0-9+/=]{20,}|QUl6YV[A-Za-z0-9+/=]{20,}")
    leaks = []
    for folder in ("OpenVision", "OpenVisionTests", "scripts", ".github"):
        for path in (repo / folder).rglob("*"):
            if path.is_file() and path.suffix in {".swift", ".py", ".sh", ".yml", ".yaml", ".plist", ".xcconfig", ".json", ".md"}:
                if key_patterns.search(path.read_text(encoding="utf-8", errors="ignore")):
                    leaks.append(str(path.relative_to(repo)))
    check("security", not leaks, "no Gemini API keys in source" + ("" if not leaks else f" — FOUND in {leaks}"))

    # --- Warnings
    build_ipa = repo / ".github/workflows/build-ipa.yml"
    if build_ipa.exists() and "push:" not in build_ipa.read_text(encoding="utf-8"):
        warn("ci", "build-ipa.yml only runs on workflow_dispatch; blueprint §6.1 says it also runs on push to main.")

    width = max(len(r[1]) for r in RESULTS)
    for status, check_id, msg in RESULTS:
        print(f"[{status}] {check_id.ljust(width)}  {msg}")
    failures = sum(1 for r in RESULTS if r[0] == "FAIL")
    print(f"\n{len(RESULTS) - failures} passed/warned, {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
