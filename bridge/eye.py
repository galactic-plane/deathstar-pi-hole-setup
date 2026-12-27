"""The Eye: local object detection + vision description for the Bridge.

Detection: YOLO11n ONNX on Pi CPU. Description: Florence-2 base ONNX
(detailed caption + dense region phrase) on Pi CPU. Frames are
processed in memory, never stored.
"""
import base64
import io
import json
import os
import re
import subprocess
import threading
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODEL = HERE / "eye-assets" / "yolo11n.onnx"
OLLAMA = "http://127.0.0.1:11434"
VISION_MODEL = "florence-2-base"
FLORENCE = HERE / "eye-assets" / "florence2-base"
CLASSES = ("person bicycle car motorcycle airplane bus train truck boat "
           "traffic light fire hydrant stop sign parking meter bench bird "
           "cat dog horse sheep cow elephant bear zebra giraffe backpack "
           "umbrella handbag tie suitcase frisbee skis snowboard sports ball "
           "kite baseball bat baseball glove skateboard surfboard tennis racket "
           "bottle wine glass cup fork knife spoon bowl banana apple sandwich "
           "orange broccoli carrot hot dog pizza donut cake chair couch "
           "potted plant bed dining table toilet tv laptop mouse remote "
           "keyboard cell phone microwave oven toaster sink refrigerator book "
           "clock vase scissors teddy bear hair drier toothbrush").split()
# multi-word classes need explicit list
CLASSES = ["person","bicycle","car","motorcycle","airplane","bus","train",
 "truck","boat","traffic light","fire hydrant","stop sign","parking meter",
 "bench","bird","cat","dog","horse","sheep","cow","elephant","bear","zebra",
 "giraffe","backpack","umbrella","handbag","tie","suitcase","frisbee","skis",
 "snowboard","sports ball","kite","baseball bat","baseball glove",
 "skateboard","surfboard","tennis racket","bottle","wine glass","cup","fork",
 "knife","spoon","bowl","banana","apple","sandwich","orange","broccoli",
 "carrot","hot dog","pizza","donut","cake","chair","couch","potted plant",
 "bed","dining table","toilet","tv","laptop","mouse","remote","keyboard",
 "cell phone","microwave","oven","toaster","sink","refrigerator","book",
 "clock","vase","scissors","teddy bear","hair drier","toothbrush"]

_sess = None
_sess_lock = threading.Lock()
_detect_lock = threading.Lock()
_describe_lock = threading.Lock()
# Separate rate buckets per endpoint. Detect runs at ~2 fps sustained
# (120/min), so it must never share a bucket with describe: the old
# shared list meant 15 s of detection exhausted describe's 30/min cap
# and every tap after the first said "rate limited". Vitals and
# heartbeat/session are not rate counted at all.
_rates = {"detect": [], "describe": []}
_rate_lock = threading.Lock()

def _rate_ok(bucket, limit, window=60):
    """Return (ok, retry_after_seconds) for one endpoint's bucket."""
    now = time.time()
    with _rate_lock:
        hits = _rates.setdefault(bucket, [])
        hits[:] = [t for t in hits if now - t < window]
        if len(hits) >= limit:
            return False, max(1, int(window - (now - hits[0])) + 1)
        hits.append(now)
        return True, 0

def _session():
    global _sess
    with _sess_lock:
        if _sess is None:
            import onnxruntime as ort
            opts = ort.SessionOptions()
            opts.intra_op_num_threads = 2
            opts.inter_op_num_threads = 1
            _sess = ort.InferenceSession(str(MODEL), opts,
                                         providers=["CPUExecutionProvider"])
        return _sess

def _decode_bytes(raw, max_bytes=1500000):
    if not isinstance(raw, (bytes, bytearray)) or not raw:
        raise ValueError("bad image")
    if len(raw) > max_bytes:
        raise ValueError("image too large")
    from PIL import Image
    img = Image.open(io.BytesIO(bytes(raw))).convert("RGB")
    if img.width > 1920 or img.height > 1920:
        img.thumbnail((1920, 1920))
    return img, bytes(raw)

def _decode(data_url, max_bytes=1500000):
    if isinstance(data_url, (bytes, bytearray)):
        return _decode_bytes(data_url, max_bytes)
    if not isinstance(data_url, str) or "," not in data_url:
        raise ValueError("bad image")
    head, b64 = data_url.split(",", 1)
    if "image/" not in head:
        raise ValueError("bad image")
    return _decode_bytes(base64.b64decode(b64, validate=True), max_bytes)


# --- Florence-2 base description model (loaded on demand) ----------------
_florence = None
_florence_lock = threading.Lock()
_F_TASKS = {
    "caption": "Describe with a paragraph what is shown in the image.",
    "dense": "Locate the objects in the image, with their descriptions.",
}

class _Florence:
    def __init__(self, root):
        import onnxruntime as ort
        from tokenizers import Tokenizer
        so = ort.SessionOptions()
        so.intra_op_num_threads = 2
        so.inter_op_num_threads = 1
        def sess(name):
            return ort.InferenceSession(str(root / "onnx" / name), so,
                                        providers=["CPUExecutionProvider"])
        self.vis = sess("vision_encoder_quantized.onnx")
        self.enc = sess("encoder_model_quantized.onnx")
        self.emb = sess("embed_tokens_quantized.onnx")
        self.dec = sess("decoder_model_merged_quantized.onnx")
        self.tok = Tokenizer.from_file(str(root / "tokenizer.json"))
        cfg = json.loads((root / "config.json").read_text())["text_config"]
        self.layers = cfg["decoder_layers"]
        self.heads = cfg["decoder_attention_heads"]
        self.d = cfg["d_model"]
        added = json.loads((root / "added_tokens.json").read_text())
        self.added = {v: k for k, v in added.items()}

    def _vision_feats(self, img):
        import numpy as np
        from PIL import Image
        im = img.resize((768, 768), Image.BICUBIC)
        a = np.asarray(im).astype(np.float32) / 255.0
        mean = np.array([0.485, 0.456, 0.406], np.float32)
        std = np.array([0.229, 0.224, 0.225], np.float32)
        a = ((a - mean) / std).transpose(2, 0, 1)[None]
        return self.vis.run(None, {"pixel_values": a})[0]

    def _encode(self, feats, prompt):
        import numpy as np
        ids = np.array([self.tok.encode(prompt).ids], dtype=np.int64)
        temb = self.emb.run(None, {"input_ids": ids})[0]
        embeds = np.concatenate([feats, temb], axis=1)
        mask = np.ones((1, embeds.shape[1]), dtype=np.int64)
        hidden = self.enc.run(None, {"attention_mask": mask,
                                     "inputs_embeds": embeds})[0]
        return hidden, mask

    def _decode_text(self, ids):
        out = []
        for i in ids:
            if i in self.added:
                out.append(self.added[i])
            elif i in (0, 1, 2):
                continue
            else:
                out.append(self.tok.decode([int(i)]))
        return "".join(out).replace("\u0120", " ").strip()

    def run(self, img, task, feats=None, max_new=256):
        import numpy as np
        if feats is None:
            feats = self._vision_feats(img)
        hidden, mask = self._encode(feats, _F_TASKS[task])
        cur = np.array([[2]], dtype=np.int64)
        past = None
        generated = []
        for step in range(max_new):
            embeds = self.emb.run(None, {"input_ids": cur})[0]
            feeds = {"encoder_attention_mask": mask,
                     "encoder_hidden_states": hidden,
                     "inputs_embeds": embeds,
                     "use_cache_branch": np.array([past is not None])}
            for l in range(self.layers):
                for kind in ("decoder", "encoder"):
                    for kv in ("key", "value"):
                        name = "past_key_values.%d.%s.%s" % (l, kind, kv)
                        if past is None:
                            feeds[name] = np.zeros(
                                (1, self.heads, 0, self.d // self.heads),
                                dtype=np.float32)
                        else:
                            feeds[name] = past["present.%d.%s.%s" % (l, kind, kv)]
            outs = self.dec.run(None, feeds)
            names = [o.name for o in self.dec.get_outputs()]
            newpast = dict(zip(names[1:], outs[1:]))
            if past is not None:
                for k in list(newpast):
                    if ".encoder." in k:
                        newpast[k] = past[k]
            past = newpast
            logits = outs[0][0, -1].copy()
            if step == 0:
                nxt = 0
            else:
                if len(generated) >= 2:
                    banned = [generated[i + 2]
                              for i in range(len(generated) - 2)
                              if generated[i:i + 2] == generated[-2:]]
                    if banned:
                        logits[banned] = -1e9
                nxt = int(np.argmax(logits))
            if nxt == 2 and step > 0:
                break
            generated.append(nxt)
            cur = np.array([[nxt]], dtype=np.int64)
        return self._decode_text(generated), feats

def _get_florence():
    global _florence
    with _florence_lock:
        if _florence is None:
            _florence = _Florence(FLORENCE)
            _log("loaded %s" % VISION_MODEL)
        return _florence

def _release_florence(reason="exit"):
    global _florence
    with _florence_lock:
        was = _florence is not None
        _florence = None
    if was:
        import gc; gc.collect()
        _log("released %s (%s)" % (VISION_MODEL, reason))
    return was

def _dense_phrase(text):
    """Pick the dense-region phrase whose box covers the crop centre,
    else the largest region. Florence loc tokens are 0-999 coords."""
    import re
    best = None
    for m in re.finditer(r"([^<]+?)((?:<loc_\d+>){4})", text or ""):
        phrase = m.group(1).strip(" .")
        locs = [int(v) for v in re.findall(r"<loc_(\d+)>", m.group(2))]
        if not phrase or len(locs) != 4:
            continue
        x1, y1, x2, y2 = locs
        area = max(0, x2 - x1) * max(0, y2 - y1)
        centre = x1 <= 500 <= x2 and y1 <= 500 <= y2
        score = (1 if centre else 0, area)
        if best is None or score > best[0]:
            best = (score, phrase)
    return best[1] if best else None

# --- Session tracking, vitals, idle cleanup -------------------------------
STATE_FILE = HERE / "eye_session.json"
CLEANUP_LOG = HERE / "eye-cleanup.log"
IDLE_SECONDS = int(os.environ.get("EYE_IDLE_SECONDS", "120"))
_state_lock = threading.Lock()
_detect_times = []

def _log(msg):
    try:
        with open(CLEANUP_LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg))
    except Exception:
        pass

def _read_state():
    try:
        st = json.loads(STATE_FILE.read_text())
    except Exception:
        return {}
    return st if isinstance(st, dict) else {}

def _write_state(st):
    # Unique tmp per process/thread: Bridge and watchdog cron share
    # this file, and a shared tmp name lets concurrent writers
    # clobber each other's replace.
    tmp = STATE_FILE.with_name("%s.%d.%d.tmp" % (
        STATE_FILE.name, os.getpid(), threading.get_ident()))
    try:
        tmp.write_text(json.dumps(st))
        tmp.replace(STATE_FILE)
    except Exception:
        try:
            tmp.unlink()
        except Exception:
            pass
        raise

def _as_float(value):
    try:
        return float(value or 0)
    except (TypeError, ValueError):
        return 0.0

def touch(kind="activity"):
    now = time.time()
    with _state_lock:
        st = _read_state()
        if kind == "start" or not st.get("active"):
            st = {"active": True, "started": now}
        st["active"] = True
        st["last_activity"] = now
        st["last_kind"] = kind
        _write_state(st)
    return st

def unload_vision(reason="exit"):
    """Release Florence-2 session; qwen3 classifier untouched."""
    return _release_florence(reason)

def end_session(reason="exit"):
    was_active = False
    state_ok = True
    try:
        with _state_lock:
            st = _read_state()
            was_active = bool(st.get("active"))
            _write_state({"active": False, "ended": time.time(),
                          "reason": reason})
    except Exception as e:
        # Still unload below; report ended=False so the watchdog
        # keeps retrying until the state write lands.
        state_ok = False
        _log("session end state write failed (%s): %s" % (reason, e))
    unloaded = unload_vision(reason)
    # Release ONNX session too; recreated lazily on next start.
    global _sess
    with _sess_lock:
        _sess = None
    _log("session ended (%s), was_active=%s" % (reason, was_active))
    return {"ok": state_ok, "ended": state_ok, "unloaded": unloaded}

def cleanup_idle(idle_seconds=None):
    """Watchdog: if Eye session idle too long, unload + clear. Cron-safe."""
    idle_seconds = IDLE_SECONDS if idle_seconds is None else idle_seconds
    st = _read_state()
    if not st.get("active"):
        return {"ok": True, "action": "none", "reason": "no active session"}
    now = time.time()
    last = _as_float(st.get("last_activity")) or _as_float(st.get("started"))
    # A describe in flight heartbeats from client; also honour busy stamp.
    busy_until = _as_float(st.get("describe_until"))
    if now < busy_until:
        return {"ok": True, "action": "none", "reason": "describe in flight"}
    idle = now - last
    if idle < idle_seconds:
        return {"ok": True, "action": "none", "idle_s": round(idle)}
    _log("idle cleanup: %.0fs idle (limit %ss)" % (idle, idle_seconds))
    try:
        # Florence lives in the Bridge process; ask it (localhost auth
        # bypass) to end the session so the session memory is released.
        payload = json.dumps({"action": "end",
                              "reason": "idle-timeout"}).encode()
        req = urllib.request.Request(
            "http://127.0.0.1:8080/api/eye/session", data=payload,
            headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as r:
            out = json.loads(r.read())
    except Exception as e:
        # Do NOT clear state here: end_session() in this cron process
        # would only flip active to false, release nothing in the
        # Bridge, and defeat every later retry -- leaking Florence
        # if the Bridge was merely hung/restarting. Leave the session
        # active so the next watchdog run retries; if the Bridge is
        # truly dead its models died with it and the first run after
        # it returns clears the stale session.
        _log("idle cleanup via Bridge failed (%s); "
             "leaving session active for retry" % e)
        return {"ok": False, "action": "deferred",
                "reason": "bridge unreachable; session left active",
                "idle_s": round(idle)}
    if not isinstance(out, dict) or not out.get("ok") \
            or not out.get("ended", True):
        _log("idle cleanup via Bridge not confirmed: %s; "
             "leaving session active for retry" % (out,))
        return {"ok": False, "action": "deferred",
                "reason": "bridge did not confirm session end",
                "idle_s": round(idle)}
    _log("idle cleanup via Bridge: %s" % out)
    out["action"] = "cleaned"; out["idle_s"] = round(idle)
    return out

def vitals():
    temp_c = None
    try:
        temp_c = round(int(Path("/sys/class/thermal/thermal_zone0/temp").read_text()) / 1000, 1)
    except Exception:
        pass
    load = list(os.getloadavg())
    mem = {}
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            k, _, v = line.partition(":")
            if k in ("MemTotal", "MemAvailable"):
                mem[k] = int(v.split()[0]) * 1024
    except Exception:
        pass
    throttled = None; throttle_now = None; throttled_ever = None
    try:
        out = subprocess.run(["sudo", "-n", "vcgencmd", "get_throttled"], capture_output=True,
                             text=True, timeout=3).stdout.strip()
        val = int(out.split("=")[1], 16)
        # Bits 0-3 now / 16-19 since boot: under-voltage, freq
        # capped, throttling, soft temperature limit. 0x7/0x70000
        # omitted the soft-temp bits 3/19.
        throttle_now = bool(val & 0xF)
        throttled_ever = bool(val & 0xF0000)
        throttled = out
    except Exception:
        pass
    models = []
    try:
        with urllib.request.urlopen(OLLAMA + "/api/ps", timeout=3) as r:
            models = [m.get("name") for m in json.loads(r.read()).get("models", [])]
    except Exception:
        models = []
    now = time.time()
    recent = [t for t in _detect_times if now - t < 5]
    st = _read_state()
    return {"ok": True, "temp_c": temp_c, "load": [round(x, 2) for x in load],
            "mem_total": mem.get("MemTotal"), "mem_available": mem.get("MemAvailable"),
            "mem_used_pct": (round(100 * (1 - mem["MemAvailable"] / mem["MemTotal"]), 1)
                             if mem.get("MemTotal") else None),
            "throttled": throttled, "throttling_now": throttle_now,
            "throttled_since_boot": throttled_ever,
            "models_loaded": models,
            "vision_loaded": _florence is not None,
            "vision_model": VISION_MODEL,
            "detect_fps": round(len(recent) / 5, 1),
            "detect_ms": st.get("last_detect_ms"),
            "session_active": bool(st.get("active")),
            "idle_s": round(now - st["last_activity"]) if st.get("last_activity") else None}

def detect(data_url):
    touch("frame")
    # 2 fps sustained = 120/min; 300/min leaves headroom for bursts
    # and a second viewer without letting a runaway client flood.
    ok, retry = _rate_ok("detect", limit=300)
    if not ok:
        return {"ok": False, "retry_after": retry,
                "error": "Detection rate limited \u2014 retry in %ds." % retry}
    if not _detect_lock.acquire(blocking=False):
        return {"ok": True, "busy": True, "detections": []}
    try:
        t0 = time.time()
        img, _ = _decode(data_url)
        import numpy as np
        W, H = img.size
        # Dynamic model: rectangular input matching frame aspect
        # (multiples of 32, longest side 416). Portrait visible-crop
        # frames no longer waste most of a square letterbox, which
        # improves both speed and small-object resolution.
        size = 416
        scale = min(size / W, size / H)
        nw = max(32, min(size, round(W * scale / 32) * 32))
        nh = max(32, min(size, round(H * scale / 32) * 32))
        from PIL import Image
        resized = img.resize((nw, nh), Image.BILINEAR)
        scale_x, scale_y = nw / W, nh / H
        arr = np.asarray(resized, dtype=np.float32) / 255.0
        arr = arr.transpose(2, 0, 1)[None]
        sess = _session()
        out = sess.run(None, {sess.get_inputs()[0].name: arr})[0][0]  # 84 x N
        out = out.T
        boxes = []
        for row in out:
            scores = row[4:]
            cls = int(scores.argmax())
            conf = float(scores[cls])
            if conf < 0.35:
                continue
            cx, cy, w, h = [float(v) for v in row[:4]]
            x1 = (cx - w / 2) / scale_x
            y1 = (cy - h / 2) / scale_y
            x2 = (cx + w / 2) / scale_x
            y2 = (cy + h / 2) / scale_y
            boxes.append([x1, y1, x2, y2, conf, cls])
        # NMS
        boxes.sort(key=lambda b: -b[4])
        kept = []
        for b in boxes:
            ok = True
            for k in kept:
                if b[5] != k[5]:
                    continue
                ix1, iy1 = max(b[0], k[0]), max(b[1], k[1])
                ix2, iy2 = min(b[2], k[2]), min(b[3], k[3])
                inter = max(0, ix2 - ix1) * max(0, iy2 - iy1)
                area_b = (b[2]-b[0]) * (b[3]-b[1])
                area_k = (k[2]-k[0]) * (k[3]-k[1])
                if inter / max(1e-6, area_b + area_k - inter) > 0.45:
                    ok = False
                    break
            if ok:
                kept.append(b)
            if len(kept) >= 20:
                break
        dets = [{"label": CLASSES[b[5]], "confidence": round(b[4], 3),
                 "x": round(max(0, b[0]) / W, 4), "y": round(max(0, b[1]) / H, 4),
                 "w": round(min(W, b[2]) - max(0, b[0]), 1) / W,
                 "h": round(min(H, b[3]) - max(0, b[1]), 1) / H}
                for b in kept]
        for d in dets:
            d["w"] = round(d["w"], 4); d["h"] = round(d["h"], 4)
        ms = round((time.time() - t0) * 1000)
        _detect_times.append(time.time()); del _detect_times[:-50]
        with _state_lock:
            st = _read_state(); st["last_detect_ms"] = ms; _write_state(st)
        return {"ok": True, "detections": dets, "width": W, "height": H, "ms": ms}
    except Exception as e:
        return {"ok": False, "error": "detection failed: %s" % e}
    finally:
        _detect_lock.release()

def describe(data_url, label, confidence):
    touch("describe")
    # Busy lock first: a tap while Florence is examining is "busy",
    # not "rate limited", and must not consume rate budget or stamp
    # describe_until (which would defer the idle watchdog).
    if not _describe_lock.acquire(blocking=False):
        return {"ok": False, "busy": True,
                "error": "Core busy examining another object \u2014 "
                         "try again in a few seconds."}
    # The lock is released in the outer finally, unconditionally:
    # a state-write failure (stamp or clear) must never leak it, or
    # every later describe reports busy until the Bridge restarts.
    # The describe_until clear is still attempted before release so
    # the next describe/watchdog never sees a stale busy stamp from
    # a finished call.
    try:
        # Florence takes ~14 s and the busy lock serializes calls, so
        # ~4/min is the natural ceiling; 30/min in its own bucket only
        # stops abuse, never normal tapping.
        ok, retry = _rate_ok("describe", limit=30)
        if not ok:
            return {"ok": False, "retry_after": retry,
                    "error": "Describe rate limited \u2014 retry in %ds." % retry}
        try:
            with _state_lock:
                st = _read_state()
                st["describe_until"] = time.time() + 240
                _write_state(st)
            t0 = time.time()
            img, raw = _decode(data_url, max_bytes=2000000)
            label = str(label or "object")[:60]
            fl = _get_florence()
            text, feats = fl.run(img, "caption")
            text = re.sub(r"<loc_\d+>", "", text or "").strip()
            if not text:
                raise ValueError("empty vision response")
            phrase = None
            if time.time() - t0 < 60:
                try:
                    dense, _ = fl.run(img, "dense", feats=feats)
                    phrase = _dense_phrase(dense)
                except Exception as e:
                    _log("dense region caption failed: %s" % e)
            return {"ok": True, "label": label, "confidence": confidence,
                    "description": text, "phrase": phrase,
                    "model": VISION_MODEL,
                    "ms": round((time.time() - t0) * 1000)}
        except Exception as e:
            return {"ok": False, "error": "vision model unavailable: %s" % e,
                    "label": str(label or "object")[:60],
                    "fallback": "Detected as %s. The vision model could not "
                                "examine it right now." % str(label or "object")[:60]}
        finally:
            try:
                with _state_lock:
                    st = _read_state()
                    st.pop("describe_until", None)
                    _write_state(st)
            except Exception as e:
                _log("describe_until clear failed: %s" % e)
    finally:
        _describe_lock.release()
