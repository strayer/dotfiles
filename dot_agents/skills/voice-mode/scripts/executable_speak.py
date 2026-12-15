#!/usr/bin/env python3
"""Speak a short text through the default audio output with a local TTS model.

    speak.py [--lang de|en] [--wait] "text"   queue the text and return at once
    speak.py --pause | --resume               hold playback and the queue, go on
    speak.py --skip                           drop the text that is being spoken
    speak.py --stop                           silence playback, drop the queue,
                                              stop the server
    speak.py --status                         is the server running?

The model runs in mlx-audio's OpenAI-compatible server (installed by
`dot-services install mlx-audio`). The first call starts the server in the
background; it keeps the model in memory (about 3 GB) and is stopped again
after IDLE_SECONDS without speech. Calls from several agent sessions are
played one after the other in the order of the calls, never on top of each
other.

Everything lives in ~/.cache/voice-mode: locks, pid files and speak.log, which
is where a failed background call reports its error. Two things there are an
interface, read and written by the voice-queue app (dot_bin/voice-queue.swift)
as well:

    queue/<time>-<pid>.json   one waiting text: {"text", "lang", "label"}. The
                              first by name is the one being spoken. Deleting
                              a file drops its text.
    paused                    exists while playback is paused
"""

import argparse
import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from pathlib import Path

MODEL = "mlx-community/Voxtral-4B-TTS-2603-mlx-4bit"
VOICES = {"de": "de_female", "en": "neutral_female"}
SAMPLE_RATE = 24000  # Voxtral's output rate; the streamed PCM carries no header
LEAD_IN_SECONDS = 1.0
HOST = "127.0.0.1"
PORT = 8791
IDLE_SECONDS = 30 * 60
MAX_CHARS = 600
STALE_TICKET_SECONDS = 5 * 60
MUSIC_APPS = ("Spotify", "Music")  # turned down while a text is spoken
MUSIC_FACTOR = 0.3

STATE = Path.home() / ".cache/voice-mode"
LOG = STATE / "speak.log"
LAST_USED = STATE / "last-used"
QUEUE = STATE / "queue"
PAUSED = STATE / "paused"
DUCKED = STATE / "ducked.json"
SERVER_PID = STATE / "server.pid"
PLAYER_PID = STATE / "player.pid"
BASE_URL = f"http://{HOST}:{PORT}"


def server_binary():
    found = shutil.which("mlx_audio.server")
    if found:
        return found
    fallback = Path.home() / ".local/bin/mlx_audio.server"
    return str(fallback) if fallback.exists() else None


def model_is_cached():
    hub = Path(os.environ.get("HF_HOME", Path.home() / ".cache/huggingface")) / "hub"
    return (hub / ("models--" + MODEL.replace("/", "--"))).is_dir()


@contextmanager
def locked(name):
    with open(STATE / name, "w") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield


def server_is_up():
    try:
        urllib.request.urlopen(f"{BASE_URL}/v1/models", timeout=2).close()
        return True
    except urllib.error.HTTPError:
        return True
    except OSError:
        return False


def read_pid(path):
    try:
        return int(path.read_text())
    except (OSError, ValueError):
        return None


def kill(path):
    pid = read_pid(path)
    if pid and pid > 1:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    path.unlink(missing_ok=True)


def detach(args):
    """Run this script again in its own session, logging to speak.log."""
    with open(LOG, "a") as log:
        subprocess.Popen(
            [sys.executable, __file__, *args],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=log,
            start_new_session=True,
        )


def serve():
    """Run the TTS server until it has been idle for IDLE_SECONDS."""
    SERVER_PID.write_text(str(os.getpid()))
    LAST_USED.touch()
    server = subprocess.Popen(
        [server_binary(), "--host", HOST, "--port", str(PORT), "--log-dir", str(STATE / "server-logs")],
        cwd=STATE,
    )
    signal.signal(signal.SIGTERM, lambda *_: server.terminate())
    while server.poll() is None:
        time.sleep(15)
        if time.time() - LAST_USED.stat().st_mtime > IDLE_SECONDS:
            print(f"server idle for {IDLE_SECONDS}s, stopping", flush=True)
            server.terminate()
    if read_pid(SERVER_PID) == os.getpid():
        SERVER_PID.unlink(missing_ok=True)


def ensure_server():
    with locked("server.lock"):
        if server_is_up():
            return
        detach(["--serve"])
        deadline = time.time() + 90
        while time.time() < deadline:
            if server_is_up():
                return
            time.sleep(0.3)
        raise RuntimeError("the TTS server did not come up within 90s")


def request_speech(text, lang):
    body = {
        "model": MODEL,
        "voice": VOICES[lang],
        "input": text,
        "response_format": "pcm",
        "stream": True,
        "streaming_interval": 0.5,
    }
    request = urllib.request.Request(
        f"{BASE_URL}/v1/audio/speech",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    # The first request loads the model, and downloads it if it is missing.
    return urllib.request.urlopen(request, timeout=120 if model_is_cached() else 1800)


def play(text, lang, ticket):
    """Stream the speech into player.py. The model gets the text as a whole."""
    # player.py needs sounddevice, which the mlx-audio tool's Python has.
    tool_python = Path(server_binary()).resolve().parent / "python"
    player = subprocess.Popen(
        [str(tool_python), str(Path(__file__).with_name("player.py")),
         str(SAMPLE_RATE), str(LEAD_IN_SECONDS), str(PAUSED)],
        stdin=subprocess.PIPE,
        bufsize=0,  # nothing left to flush into a player that was stopped
    )
    PLAYER_PID.write_text(str(player.pid))
    try:
        with request_speech(text, lang) as response:
            while chunk := response.read(4096):
                player.stdin.write(chunk)
        player.stdin.close()
    except BrokenPipeError:
        pass  # the player was stopped
    finally:
        if player.poll() is None and not player.stdin.closed:
            player.kill()  # the request failed: don't leave it playing silence
        player.wait()
        PLAYER_PID.unlink(missing_ok=True)
    if player.returncode and ticket.exists():
        raise RuntimeError(f"audio player exited with status {player.returncode}")


def osascript(script):
    result = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=5)
    return result.stdout.strip()


def duck_music():
    """Turn down the music players that are playing and note their volume.

    Only their own volume control is used, so only apps that have a
    scriptable one are covered. A running app is asked; none is launched.
    """
    if DUCKED.exists():
        return  # still turned down from the text before this one
    volumes = {}
    for app in MUSIC_APPS:
        if subprocess.run(["/usr/bin/pgrep", "-xq", app]).returncode != 0:
            continue
        try:
            state = osascript(f'tell application "{app}" to return (player state as text) & " " & sound volume')
            if state.startswith("playing "):
                volumes[app] = int(state.split()[1])
                osascript(f'tell application "{app}" to set sound volume to {round(volumes[app] * MUSIC_FACTOR)}')
        except (subprocess.TimeoutExpired, ValueError, IndexError):
            pass  # no Automation permission, or the app doesn't answer
    if volumes:
        DUCKED.write_text(json.dumps(volumes))


def restore_music():
    try:
        volumes = json.loads(DUCKED.read_text())
    except (OSError, ValueError):
        return
    DUCKED.unlink(missing_ok=True)
    for app, volume in volumes.items():
        try:
            osascript(f'tell application "{app}" to set sound volume to {volume}')
        except subprocess.TimeoutExpired:
            pass


def tickets():
    return sorted(QUEUE.glob("*.json"), key=lambda entry: entry.name)


def take_ticket(text, lang):
    """Put the text into the queue. Tickets sort by the time they were taken."""
    QUEUE.mkdir(exist_ok=True)
    ticket = QUEUE / f"{time.time_ns():020d}-{os.getpid()}.json"
    # Written under another name first: a reader never sees half a ticket.
    draft = ticket.with_suffix(".draft")
    draft.write_text(json.dumps({"text": text, "lang": lang, "label": Path.cwd().name}))
    draft.rename(ticket)
    return ticket


def wait_for_turn(ticket):
    """Block until the ticket is first in the queue and playback isn't paused.

    False if the ticket was removed: by --stop, --skip or the voice-queue app.
    """
    while ticket.exists():
        first = next(iter(tickets()), ticket)
        if first == ticket and not PAUSED.exists():
            return True
        try:
            stale = time.time() - first.stat().st_mtime > STALE_TICKET_SECONDS
            if first != ticket and stale and not PAUSED.exists():
                # A paused session or model download can outlive the timeout.
                # Only discard a ticket whose worker no longer holds the lock.
                with first.open() as handle:
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        first.unlink(missing_ok=True)
        except FileNotFoundError:
            pass
        time.sleep(0.1)
    return False


def speak(ticket):
    queued_at = time.time()
    try:
        handle = ticket.open()
    except FileNotFoundError:
        return  # skipped before the background worker started
    with handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            if not wait_for_turn(ticket):
                return
            with locked("play.lock"):
                if not ticket.exists():
                    return
                ensure_server()
                if not ticket.exists():
                    return
                data = json.load(handle)
                text = data["text"]
                LAST_USED.touch()
                print(f"{time.strftime('%F %T')} speaking {len(text)} characters", flush=True)
                duck_music()
                if ticket.exists():
                    play(text, data["lang"], ticket)
                result = "done" if ticket.exists() else "skipped"
                print(f"{time.strftime('%F %T')} {result} after {time.time() - queued_at:.1f}s", flush=True)
                LAST_USED.touch()
        finally:
            ticket.unlink(missing_ok=True)
            if not tickets():
                restore_music()


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("text", nargs="?", help="what to say; - reads it from stdin")
    parser.add_argument("--lang", choices=sorted(VOICES), default="de", help="language of the text (default: de)")
    parser.add_argument("--wait", action="store_true", help="return only when the text has been spoken")
    parser.add_argument("--pause", action="store_true", help="hold playback and the queue")
    parser.add_argument("--resume", action="store_true", help="go on after --pause")
    parser.add_argument("--skip", action="store_true", help="drop the text that is being spoken")
    parser.add_argument("--stop", action="store_true", help="silence playback, drop queued texts, stop the server")
    parser.add_argument("--status", action="store_true", help="show whether the server is running")
    parser.add_argument("--serve", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--ticket", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    os.umask(0o077)  # Queue entries contain private text and project names.
    STATE.mkdir(parents=True, exist_ok=True)

    if args.serve:
        return serve()
    if args.pause:
        PAUSED.touch()
        print("paused")
        return
    if args.resume:
        PAUSED.unlink(missing_ok=True)
        print("resumed")
        return
    if args.skip:
        for ticket in tickets()[:1]:
            ticket.unlink(missing_ok=True)
        kill(PLAYER_PID)
        print("skipped")
        return
    if args.stop:
        shutil.rmtree(QUEUE, ignore_errors=True)
        PAUSED.unlink(missing_ok=True)
        restore_music()
        kill(PLAYER_PID)
        kill(SERVER_PID)
        print("stopped")
        return
    if args.status:
        state = "running" if server_is_up() else "not running (starts with the next text)"
        print(f"server: {state}\nmodel: {MODEL}\nlog: {LOG}")
        return

    if not server_binary():
        sys.exit("mlx_audio.server not found: run `dot-services install mlx-audio`")
    if args.ticket:
        ticket = args.ticket
        if ticket.parent != QUEUE or ticket.suffix != ".json" or ticket.is_symlink():
            parser.error("invalid queue ticket")
    else:
        text = sys.stdin.read() if args.text == "-" else args.text
        text = " ".join((text or "").split())
        if not text:
            parser.error("no text given")
        if len(text) > MAX_CHARS:
            sys.exit(f"text has {len(text)} characters, the limit is {MAX_CHARS}: say less")
        # Assign the order before detaching. Keep text out of worker arguments.
        ticket = take_ticket(text, args.lang)
    if args.wait or args.ticket:
        try:
            speak(ticket)
        except Exception as error:
            sys.exit(f"{time.strftime('%F %T')} speak failed: {error}")
        return
    try:
        detach(["--ticket", str(ticket)])
    except OSError:
        ticket.unlink(missing_ok=True)
        raise
    note = "" if model_is_cached() else " (first use: the model, about 2.5 GB, is downloaded before anything is heard)"
    print(f"queued{note}")


if __name__ == "__main__":
    main()
