import Foundation

/// Runs only for the lifetime of the audio SSH channel. Never reads a robot
/// credential or starts a motion client. No conversation text in argv.
enum ChatAudioBridge {
    static let remote = #"""
    py="$HOME/miniconda3/envs/tv/bin/python"
    if [ ! -x "$py" ]; then py=python3; fi
    exec "$py" -Bu -c '
    \#(program)
    '
    """#

    static let program = #"""
    import base64, json, os, re, select, socket, struct, threading
    # Some SDK versions print to stdout. Only our framed messages go to SSH.
    out = os.fdopen(os.dup(1), "wb")
    os.dup2(2, 1)
    lock = threading.RLock()
    def emit(*parts):
        with lock:
            out.write(b" ".join(parts) + b"\n")
            out.flush()

    # These topics report global speaker events, not a TTS request ID.
    # Never forward transcripts. Require a start and end on the same topic.
    subscribers = []
    playing = None
    started = set()
    def playback_state(msg, topic):
        global playing
        with lock:
            if playing is None:
                return
            try:
                state = json.loads(msg.data).get("play_state")
            except (AttributeError, ValueError, TypeError, RecursionError):
                return
            if type(state) is not int:
                return
            if state == 1:
                if not started:
                    emit(b"START", playing)
                started.add(topic)
            elif state == 0 and topic in started:
                emit(b"DONE", playing)
                playing = None

    def cancel(tag):
        global playing
        # TTS has no per-request PlayStop. Leave unrelated audio alone.
        with lock:
            if playing == tag:
                playing = None

    client = None
    def speaker():
        global client
        if client is None:
            from unitree_sdk2py.core.channel import ChannelFactoryInitialize
            from unitree_sdk2py.g1.audio.g1_audio_client import AudioClient
            ChannelFactoryInitialize(0, "br0")
            c = AudioClient()
            c.SetTimeout(3.0)
            c.Init()
            client = c
            for topic in ("rt/audio_msg", "rt/audio_msg/filter"):
                try:
                    from unitree_sdk2py.core.channel import ChannelSubscriber
                    from unitree_sdk2py.idl.std_msgs.msg.dds_ import String_
                    sub = ChannelSubscriber(topic, String_)
                    sub.Init(lambda msg, source=topic: playback_state(msg, source), 10)
                    subscribers.append(sub)
                except Exception:
                    pass  # Older SDKs may not provide playback events.
        return client

    tts_index = 0
    def tts(args):
        global playing, tts_index
        if len(args) < 2 or not re.fullmatch(rb"[0-9]{1,20}", args[1]):
            emit(b"ERR", b"TTS", b"0")
            return
        tag = args[1]
        try:
            if len(args) != 4 or not re.fullmatch(rb"[0-9]{1,5}", args[2]):
                raise ValueError()
            voice = int(args[2])
            raw = base64.b64decode(args[3], validate=True)
            if voice > 65535 or len(raw) > 960 or base64.b64encode(raw) != args[3]:
                raise ValueError()
            text = raw.decode("utf-8")
            if not text.strip() or "\x00" in text or len(text) > 240:
                raise ValueError()
            c = speaker()
            # Some SDK versions double tts_index instead of incrementing it.
            if hasattr(c, "tts_index"):
                tts_index = tts_index % ((1 << 30) - 1) + 1
                c.tts_index = tts_index
            with lock:
                started.clear()
                playing = tag
            result = c.TtsMaker(text, voice)
            code = result[0] if isinstance(result, tuple) else result
            if type(code) is not int:
                raise ValueError()
        except Exception:
            cancel(tag)
            emit(b"ERR", b"TTS", tag)
            return
        if code != 0:
            cancel(tag)
            emit(b"ERR", b"TTS", tag, str(code).encode())
        else:
            emit(b"ACK", tag)

    def microphone():
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            group = "239.168.123.161"
            s.bind((group, 5555))
            mreq = struct.pack("=4s4si", socket.inet_aton(group), bytes(4), socket.if_nametoindex("br0"))
            s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
            return s
        except Exception:
            s.close()
            raise

    def run():
        mic = None
        buf = b""
        emit(b"READY")
        try:
            while True:
                ready = select.select([0, mic] if mic else [0], [], [])[0]
                if 0 in ready:
                    raw = os.read(0, 32768)
                    if not raw:
                        break
                    buf += raw
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        args = line.split(b" ")
                        op = args[0]
                        try:
                            if op in (b"MIC", b"OFF", b"TTS") and mic:
                                mic.close()
                                mic = None
                            if op == b"MIC" and re.fullmatch(rb"[0-9]+", args[1]):
                                tag = args[1]
                                mic = microphone()
                            elif op in (b"GET", b"SET"):
                                c = speaker()
                                if op == b"SET":
                                    v = int(args[1])
                                    if not 0 <= v <= 100 or c.SetVolume(v) != 0:
                                        raise ValueError()
                                code, result = c.GetVolume()
                                v = result["volume"]
                                if code != 0 or type(v) is not int or not 0 <= v <= 100:
                                    raise ValueError()
                                emit(b"VOLUME", str(v).encode())
                            elif op == b"TTS":
                                tts(args)
                            elif op == b"CANCEL" and len(args) == 2:
                                cancel(args[1])
                        except Exception:
                            emit(b"ERR", op)
                    if len(buf) > 24000:
                        break
                if mic and mic in ready:
                    pcm = mic.recv(65535)
                    if pcm and len(pcm) % 2 == 0:
                        emit(b"PCM", tag, base64.b64encode(pcm))
        finally:
            if mic:
                mic.close()
            for sub in subscribers:
                sub.Close()
    run()
    """#
}
