# Taza Voice: локальный движок распознавания речи.
# Держит модель Whisper turbo в памяти и отвечает приложению по http://127.0.0.1:<port>.
# Всё работает на Маке, без интернета.
import argparse, json, os, re, subprocess, sys, tempfile, threading, time, wave
from difflib import SequenceMatcher
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import queue
import numpy as np

# Быстрый движок под Apple Silicon (MLX). Если его нет, работает faster-whisper.
try:
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    import mlx_whisper
    BACKEND = "mlx"
except Exception:
    mlx_whisper = None
    BACKEND = "fw"
# Модель лежит в папке Taza, а не в ~/.cache: оттуда её стирают программы-чистильщики
LOCAL_MODEL = os.path.expanduser("~/.tazavoice/models/whisper-large-v3-turbo")
MLX_REPO = LOCAL_MODEL if os.path.exists(os.path.join(LOCAL_MODEL, "config.json")) else "mlx-community/whisper-large-v3-turbo"

# Расшифровки звонков пишутся только сюда (защита: движок не пишет файлы где попало)
MEETINGS_DIR = os.path.realpath(os.path.expanduser("~/Documents/Taza Voice/Встречи"))

FFMPEG = next((p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg") if os.path.exists(p)), "ffmpeg")
LOCK = threading.Lock()
MODEL = None
DEVICE = "?"

# Типичные «галлюцинации» Whisper на тишине
JUNK = ("продолжение следует", "субтитры", "спасибо за просмотр", "dimatorzok", "редактор субтитров",
        "подписывайтесь на канал")


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


JOBS = queue.Queue()

# Локальная языковая модель (Qwen) для «причесать» и сортировки звонков. Необязательна:
# если папки нет, программа обходится Claude или вставляет текст как есть.
LLM_ROOT = os.path.expanduser("~/.tazavoice/models/llm")
try:                                   # какую модель взять, программа пишет в ~/.tazavoice/llm.txt
    LLM_NAME = open(os.path.expanduser("~/.tazavoice/llm.txt"), encoding="utf-8").read().strip()
except OSError:
    LLM_NAME = ""
LLM_NAME = os.path.basename(LLM_NAME) or "Qwen3.5-4B-MLX-4bit"
LLM_DIR = os.path.join(LLM_ROOT, LLM_NAME)
LLM = None


def llm_available():
    if not os.path.exists(os.path.join(LLM_DIR, "config.json")):
        return False
    try:
        import mlx_lm  # noqa: F401
        return True
    except Exception:
        return False


def _llm(system, user, max_tokens):
    """Выполняется в потоке модели, как и распознавание: MLX любит один поток."""
    global LLM
    from mlx_lm import load, generate
    if LLM is None:
        LLM = load(LLM_DIR)
        log("загружена модель", LLM_NAME)
    model, tok = LLM
    msgs = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    prompt = tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
    return generate(model, tok, prompt=prompt, max_tokens=max_tokens)


def do_llm(req):
    if not llm_available():
        raise RuntimeError("нет локальной модели")
    t = time.time()
    text = run(_llm, str(req.get("system", "")), str(req.get("user", "")), min(int(req.get("max_tokens", 400)), 2000))
    log(f"{LLM_NAME} {time.time() - t:.2f} с")
    return {"text": text.strip()}


def worker(path):
    """Один поток держит модель и выполняет все распознавания по очереди."""
    global MODEL, DEVICE, BACKEND
    try:
        if BACKEND == "mlx":
            try:
                mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=MLX_REPO, language="ru")
                MODEL, DEVICE = "mlx", "mlx"
            except Exception as e:                     # модели MLX нет на диске: работаем на запасной
                log("MLX не загрузился, перехожу на запасную модель:", e)
                BACKEND = "fw"
        if BACKEND != "mlx":
            from faster_whisper import WhisperModel
            for dev, ct in (("mps", "float16"), ("cpu", "int8")):
                try:
                    m = WhisperModel(path, device=dev, compute_type=ct)
                    m.transcribe(np.zeros(16000, dtype=np.float32), language="ru", beam_size=1)
                    MODEL, DEVICE = m, dev
                    break
                except Exception as e:
                    log("не вышло на", dev, e)
        log("модель загружена:", DEVICE)
        if llm_available():                            # Qwen держим тёплым, чтобы первая фраза не ждала загрузки
            try:
                _llm("Ответь: ок", "ок", 2)
            except Exception as e:
                log("модель", LLM_NAME, "не загрузилась:", e)
    except Exception as e:
        log("модель не загрузилась:", e)
    while True:
        fn, args, box, done = JOBS.get()
        try:
            box["ok"] = fn(*args)
        except Exception as e:
            box["err"] = e
        done.set()


def run(fn, *args):
    box, done = {}, threading.Event()
    JOBS.put((fn, args, box, done))
    done.wait()
    if "err" in box:
        raise box["err"]
    return box["ok"]


def speech_regions(audio, sr=16000):
    """Простой детектор речи по громкости: куски речи (начало, конец) в секундах."""
    hop = int(sr * 0.03)
    n = len(audio) // hop
    if n == 0:
        return []
    rms = np.sqrt(np.mean(audio[: n * hop].reshape(n, hop) ** 2, axis=1))
    floor = np.percentile(rms, 20)
    thr = max(0.006, floor * 3)
    on = rms > thr
    regions, start = [], None
    for i, v in enumerate(on):
        if v and start is None:
            start = i
        if not v and start is not None:
            regions.append([start, i]); start = None
    if start is not None:
        regions.append([start, n])
    merged = []
    for a, b in regions:                      # склеиваем паузы короче 0,8 с
        if merged and (a - merged[-1][1]) * 0.03 < 0.8:
            merged[-1][1] = b
        else:
            merged.append([a, b])
    out = []
    for a, b in merged:
        if (b - a) * 0.03 < 0.25:
            continue
        s0, e0 = max(0, a * 0.03 - 0.25), min(len(audio) / sr, b * 0.03 + 0.25)
        while e0 - s0 > 28:                   # модель любит куски до 30 с
            out.append((s0, s0 + 28)); s0 += 28
        out.append((s0, e0))
    return out


def read_audio(path):
    """WAV 16 кГц моно → numpy. Любой другой формат сначала переводим через ffmpeg."""
    try:
        with wave.open(path) as w:
            if w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2:
                return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768
    except Exception:
        pass
    tmp = tempfile.mktemp(suffix=".wav")
    subprocess.run([FFMPEG, "-y", "-loglevel", "error", "-i", path, "-ar", "16000", "-ac", "1",
                    "-c:a", "pcm_s16le", tmp], check=True)
    try:
        with wave.open(tmp) as w:
            return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768
    finally:
        os.remove(tmp)


def normalize(audio):
    """Поднимаем тихую дорожку. WhatsApp во время звонка сам убавляет громкость микрофона в системе,
    и наша запись выходит в 30 раз тише: Whisper её почти не слышит."""
    if len(audio) == 0:
        return audio
    peak = float(np.percentile(np.abs(audio), 99.9))
    if peak < 1e-4:
        return audio
    g = min(0.5 / peak, 100.0)               # не больше +40 дБ
    if g < 1.5:
        return audio
    log(f"дорожка тихая: усиливаю в {g:.0f} раз")
    return np.clip(audio * g, -1.0, 1.0).astype(np.float32)


def clean(text):
    t = " ".join(text.split()).strip()
    low = t.lower()
    if not t or any(j in low for j in JUNK) and len(t) < 60:
        return ""
    if low.strip(" .!") in ("реклама", "продолжение следует", "спасибо за внимание"):
        return ""
    return t


def _transcribe_chunk(audio, prompt, language, careful=False):
    """careful: для звонков. Если модель зациклилась, она пересчитывает кусок с другой «температурой»."""
    if BACKEND == "mlx":
        r = mlx_whisper.transcribe(audio, path_or_hf_repo=MLX_REPO, language=language or None,
                                   initial_prompt=prompt or None, condition_on_previous_text=False,
                                   temperature=(0.0, 0.2, 0.4) if careful else 0.0,
                                   compression_ratio_threshold=2.4)
        return [(sg["start"], sg["end"], sg["text"], sg.get("no_speech_prob", 0), sg.get("compression_ratio", 0))
                for sg in r["segments"]]
    segs, _ = MODEL.transcribe(audio, language=language or None, beam_size=1, vad_filter=False,
                               initial_prompt=prompt or None, condition_on_previous_text=False)
    return [(sg.start, sg.end, sg.text, sg.no_speech_prob, sg.compression_ratio) for sg in segs]


def is_junk(text, prompt="", cr=0.0):
    """Мусор Whisper: зацикливание, «Таааа», «ДИНАМИЧНАЯ МУЗЫКА», пересказ подсказки."""
    t = text.strip()
    if not t:
        return True
    if cr and cr > 2.4:                                   # «Таакт, Таакт, Таакт…»
        return True
    if re.search(r"(\w)\1{4,}", t):                      # «Тааааа», «Аммммм»
        return True
    words = re.findall(r"\w+", t.lower())
    if len(words) >= 6 and len(set(words)) / len(words) < 0.4:
        return True
    letters = [c for c in t if "а" <= c.lower() <= "я" or c in "ёЁ"]
    if len(words) >= 2 and len(letters) > 6 and all(c.isupper() for c in letters):   # «ДИНАМИЧНАЯ МУЗЫКА»
        return True
    if "открой фиг" in t.lower():                          # старая подсказка
        return True
    pw = set(re.findall(r"\w+", prompt.lower()))
    if pw and len(words) >= 3 and sum(w in pw for w in words) / len(words) > 0.6:
        return True                                        # модель зачитала словарь
    return False


def region_db(audio, s0, e0, sr=16000):
    x = audio[int(s0 * sr):int(e0 * sr)]
    hop = int(sr * 0.03)
    n = len(x) // hop
    if n == 0:
        return -120.0
    r = np.sqrt(np.mean(x[: n * hop].reshape(n, hop) ** 2, axis=1))
    return float(20 * np.log10(np.percentile(r, 90) + 1e-9))


def _transcribe(audio, prompt, language):
    out = []
    for s0, e0 in speech_regions(audio):
        chunk = audio[int(s0 * 16000):int(e0 * 16000)]
        for a, b, t, nsp, cr in _transcribe_chunk(chunk, prompt, language):
            t = clean(t)
            if t and nsp < 0.8 and not is_junk(t, prompt, cr):
                out.append((s0 + a, s0 + b, t))
    return out


def _transcribe_meeting(audio, prompt, language, debug=False):
    """Дорожка звонка. Тихие куски (своё эхо, шум с той стороны) не распознаём: на них Whisper сочиняет."""
    regions = speech_regions(audio)
    levels = [region_db(audio, s0, e0) for s0, e0 in regions]
    gate = max(-40.0, float(np.median(levels)) - 12) if levels else -40.0
    out = []
    for (s0, e0), lv in zip(regions, levels):
        if lv < gate:
            if debug:
                print(f"  тихо {s0:.1f} {lv:.0f} дБ < {gate:.0f}", file=sys.stderr)
            continue
        chunk = audio[int(s0 * 16000):int(e0 * 16000)]
        for a, b, t, nsp, cr in _transcribe_chunk(chunk, prompt, language, careful=True):
            t = clean(t)
            if t and not is_junk(t, prompt, cr):
                out.append((s0 + a, s0 + b, t))
            elif debug and t:
                print(f"  мусор {s0 + a:.1f}: {t[:60]}", file=sys.stderr)
    return out


def transcribe_meeting_track(audio, prompt, language, debug=False):
    return run(_transcribe_meeting, audio, prompt, language, debug)


def transcribe(audio, prompt, language):
    return run(_transcribe, audio, prompt, language)


def fmt_time(sec):
    sec = int(sec)
    return f"{sec // 3600}:{sec % 3600 // 60:02d}:{sec % 60:02d}" if sec >= 3600 else f"{sec // 60:02d}:{sec % 60:02d}"


def do_dictate(req):
    audio = read_audio(req["wav"])
    regions = speech_regions(audio)
    if not regions:
        return {"text": ""}
    # диктовка: обрезаем тишину по краям и распознаём одним куском, так быстрее и связнее
    cut = audio[int(regions[0][0] * 16000):int(regions[-1][1] * 16000)]
    t = time.time()
    parts = run(_transcribe_chunk, cut, req.get("prompt", ""), req.get("language", "ru"))
    text = clean(" ".join(clean(p[2]) for p in parts if p[3] < 0.8 and not is_junk(p[2], "", p[4])))
    log(f"диктовка {len(audio) / 16000:.1f} с (речь {len(cut) / 16000:.1f}) → {time.time() - t:.2f} с")
    return {"text": text}


def _words(t):
    return [w for w in re.findall(r"\w+", t.lower()) if len(w) >= 3]


def is_echo(s, e, t, sys_parts, pad=3.0):
    """Реплика с микрофона, которая повторяет то, что в это же время говорил собеседник."""
    near = [t2 for s2, e2, t2 in sys_parts if s2 < e + pad and e2 > s - pad]
    if not near:
        return False
    joined = " ".join(near).lower()
    if any(SequenceMatcher(None, t.lower(), t2.lower()).ratio() > 0.55 for t2 in near):
        return True
    mw = _words(t)
    if len(mw) < 2:
        return False
    sw = set(_words(joined))
    return sum(w in sw for w in mw) / len(mw) >= 0.5


def do_meeting(req):
    """Две дорожки: микрофон (я) и звук компьютера (собеседник). Склеиваем по времени."""
    me, them = req.get("me", "Я"), req.get("them", "Собеседник")
    lang = req.get("language", "ru")
    # для звонка в подсказке только словарь: фразу-пример модель зачитывала на тишине
    prompt = req.get("prompt", "").replace("Привет, открой Figma, пожалуйста.", "").strip()
    lines, dur = [], 0.0
    sys_parts = []
    if req.get("sys") and os.path.exists(req["sys"]):
        a = normalize(read_audio(req["sys"]))
        dur = max(dur, len(a) / 16000)
        sys_parts = [p for p in transcribe_meeting_track(a, prompt, lang) if p[2]]
        lines += [(s, e, them, t) for s, e, t in sys_parts]
    if req.get("mic") and os.path.exists(req["mic"]):
        a = normalize(read_audio(req["mic"]))
        dur = max(dur, len(a) / 16000)
        for s, e, t in transcribe_meeting_track(a, prompt, lang):
            if not t:
                continue
            # без наушников микрофон слышит собеседника из динамиков: такие куски выкидываем
            echo = is_echo(s, e, t, sys_parts)
            if not echo:
                lines.append((s, e, me, t))
    lines.sort(key=lambda x: x[0])
    merged = []
    for s, e, who, t in lines:
        if merged and merged[-1][2] == who and s - merged[-1][1] < 2.5:
            merged[-1] = (merged[-1][0], e, who, merged[-1][3] + " " + t)
        else:
            merged.append((s, e, who, t))
    title = str(req.get("title", "Звонок")).replace("\n", " ")
    out = os.path.realpath(req["out"])
    if not (out.startswith(MEETINGS_DIR + os.sep) and out.endswith(".md")):
        raise ValueError("расшифровку можно писать только в папку звонков")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w", encoding="utf-8") as f:
        f.write(f"# {title}\n\n")
        f.write(f"Длительность: {fmt_time(dur)}. Участники: {me}, {them}.\n\n")
        f.write("## Расшифровка\n\n")
        if not merged:
            f.write("_Речь не распознана._\n")
        for s, _, who, t in merged:
            f.write(f"**[{fmt_time(s)}] {who}:** {t}\n\n")
    log("встреча готова:", out, len(merged), "реплик")
    return {"path": out, "lines": len(merged), "duration": dur}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def allowed(self):
        """Движок отвечает только самой программе. Браузер всегда шлёт Origin / Sec-Fetch-*,
        поэтому запросы с любых сайтов отбрасываются (иначе страница в браузере могла бы
        дёргать движок на 127.0.0.1). Host проверяем от подмены DNS."""
        if self.headers.get("Origin") or self.headers.get("Sec-Fetch-Site") or self.headers.get("Sec-Fetch-Mode"):
            return False
        host = (self.headers.get("Host") or "").split(":")[0]
        return host in ("127.0.0.1", "localhost")

    def do_GET(self):
        if not self.allowed():
            return self.reply(403, {})
        if self.path == "/health":
            self.reply(200, {"ok": MODEL is not None, "device": DEVICE, "llm": LLM is not None, "llm_name": LLM_NAME})
        else:
            self.reply(404, {})

    def do_POST(self):
        if not self.allowed():
            return self.reply(403, {})
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
            if self.path == "/dictate":
                self.reply(200, do_dictate(req))
            elif self.path == "/meeting":
                self.reply(200, do_meeting(req))
            elif self.path == "/llm":
                self.reply(200, do_llm(req))
            else:
                self.reply(404, {})
        except Exception as e:
            log("ошибка:", e)
            self.reply(500, {"error": str(e)})


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=47321)
    ap.add_argument("--model", default="large-v3-turbo")
    a = ap.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), H)  # если порт занят, второй движок не нужен
    log("движок стартует, порт", a.port, "·", BACKEND)
    threading.Thread(target=worker, args=(a.model,), daemon=True).start()
    srv.serve_forever()
