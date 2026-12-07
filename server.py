import hashlib
import json
import os
import re
import sqlite3
import time
from functools import wraps
from pathlib import Path

import requests
from flask import Flask, jsonify, request

app = Flask(__name__)
app.logger.setLevel("INFO")  # Ensure webhook setup diagnostics are visible in Render logs.
DB_PATH = os.getenv("DATABASE_PATH", "azzam_vip.sqlite3")
BRIDGE_TOKEN = os.getenv("BRIDGE_TOKEN", "")
TG_TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "")
ALLOWED_CHAT = str(os.getenv("TELEGRAM_ALLOWED_CHAT_ID", "")).strip()
BOT_API = f"https://api.telegram.org/bot{TG_TOKEN}" if TG_TOKEN else ""
WEBHOOK_URL = os.getenv("TELEGRAM_WEBHOOK_URL", "https://azzam-vip.onrender.com/telegram/webhook")


def webhook_secret():
    # Telegram accepts only URL-safe characters for this header secret.
    return hashlib.sha256(BRIDGE_TOKEN.encode("utf-8")).hexdigest() if BRIDGE_TOKEN else ""


def db():
    Path(DB_PATH).parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(DB_PATH, timeout=20)
    con.row_factory = sqlite3.Row
    return con


def init_db():
    with db() as con:
        con.execute("""CREATE TABLE IF NOT EXISTS commands (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            chat_id TEXT NOT NULL,
            payload TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'queued',
            created_at INTEGER NOT NULL,
            result TEXT
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS updates (
            update_id INTEGER PRIMARY KEY
        )""")
        con.commit()


def bridge_auth(fn):
    @wraps(fn)
    def wrapped(*args, **kwargs):
        supplied = request.headers.get("Authorization", "")
        if not BRIDGE_TOKEN or supplied != f"Bearer {BRIDGE_TOKEN}":
            return jsonify(ok=False, error="unauthorized"), 401
        return fn(*args, **kwargs)
    return wrapped


def send_telegram(chat_id, text):
    if not BOT_API:
        return False
    try:
        response = requests.post(
            BOT_API + "/sendMessage",
            json={"chat_id": chat_id, "text": text},
            timeout=10,
        )
        response.raise_for_status()
        return True
    except requests.RequestException as exc:
        status = exc.response.status_code if exc.response is not None else "network"
        app.logger.error("Telegram sendMessage failed (status=%s)", status)
        return False


def enqueue(chat_id, payload):
    with db() as con:
        cur = con.execute(
            "INSERT INTO commands(chat_id,payload,created_at) VALUES(?,?,?)",
            (str(chat_id), json.dumps(payload, ensure_ascii=False), int(time.time())))
        con.commit()
        return cur.lastrowid


def parse_command(text):
    raw = " ".join((text or "").strip().split())
    low = raw.lower()
    if not raw:
        return None, "أرسل أمراً واضحاً."

    parts = raw.replace("،", " ").split()
    slash = parts[0].split("@")[0].lower() if parts else ""
    aliases = {
        "/status": {"action": "STATUS"},
        "/pause": {"action": "PAUSE"},
        "/resume": {"action": "RESUME"},
        "/account": {"action": "ACCOUNT"},
        "/balance": {"action": "ACCOUNT"},
        "/closeall": {"action": "CLOSE_ALL"},
        "/close_buy": {"action": "CLOSE_SIDE", "side": "BUY"},
        "/close_sell": {"action": "CLOSE_SIDE", "side": "SELL"},
        "/protect": {"action": "PROTECT_ALL"},
        "/cancelpending": {"action": "CANCEL_PENDING_ALL"},
    }
    if slash in aliases:
        return aliases[slash], None

    # Structured Arabic channel signal:
    # صفقة شراء الذهب XAUUSD / الدخول: 3768 / هدفك: 3778 / استوبك: 3758
    if "صفقة" in raw and ("شراء" in raw or "بيع" in raw):
        direction = "BUY" if "شراء" in raw else "SELL"
        values = {}
        for key, labels in {
            "entry": ("الدخول", "دخول"),
            "tp1": ("الهدف الأول", "هدف أول", "TP1"),
            "tp2": ("الهدف الثاني", "هدف ثاني", "TP2"),
            "tp3": ("الهدف الثالث", "هدف ثالث", "TP3"),
            "tp": ("هدفك", "الهدف", "هدف", "TP"),
            "sl": ("استوبك", "الاستوب", "وقف الخسارة", "ستوب", "SL"),
        }.items():
            for label in labels:
                match = re.search(rf"{re.escape(label)}\s*[:：]?\s*(-?\d+(?:[.,]\d+)?)", raw)
                if match:
                    values[key] = float(match.group(1).replace(",", "."))
                    break
        if "tp3" in values:
            values["tp"] = values["tp3"]
        if not all(k in values for k in ("entry", "tp", "sl")):
            return None, "الإشارة غير مكتملة. أرسل الدخول والهدف النهائي والاستوب بأرقام واضحة."
        if values["entry"] <= 0 or values["tp"] <= 0 or values["sl"] <= 0:
            return None, "أسعار الإشارة يجب أن تكون أكبر من صفر."
        if direction == "BUY" and not (values["sl"] < values["entry"] < values["tp"]):
            return None, "إشارة الشراء غير صحيحة: يجب أن يكون الاستوب أقل من الدخول والهدف أعلى منه."
        if direction == "SELL" and not (values["tp"] < values["entry"] < values["sl"]):
            return None, "إشارة البيع غير صحيحة: يجب أن يكون الهدف أقل من الدخول والاستوب أعلى منه."
        payload = {"action": "OPEN", "side": direction, "symbol": "XAUUSD",
                   "entry": values["entry"], "tp": values["tp"], "sl": values["sl"]}
        if "tp1" in values: payload["tp1"] = values["tp1"]
        if "tp2" in values: payload["tp2"] = values["tp2"]
        if "tp3" in values: payload["tp3"] = values["tp3"]
        return payload, None

    side = parts[0].upper() if parts else ""
    if side in ("BUY", "SELL", "شراء", "بيع"):
        direction = "BUY" if side in ("BUY", "شراء") else "SELL"
        nums = []
        for item in parts[1:]:
            try:
                nums.append(float(item.replace(",", ".")))
            except ValueError:
                continue
        if len(nums) >= 3:
            return {"action": "OPEN", "side": direction, "symbol": "XAUUSD",
                    "entry": nums[0], "tp": nums[1], "sl": nums[2]}, None
        if len(nums) == 0 and ("مباشر" in low or len(parts) <= 3):
            return {"action": "OPEN_MARKET", "side": direction, "symbol": "XAUUSD",
                    "tp_points": 10, "sl_points": 10}, None
        return None, "الصيغة: BUY XAUUSD ENTRY TP SL أو BUY مباشر"

    if "دخول مباشر" in raw or "مباشر" in raw:
        direction = "BUY" if ("شراء" in raw or "buy" in low) else "SELL"
        return {"action": "OPEN_MARKET", "side": direction, "symbol": "XAUUSD",
                "tp_points": 10, "sl_points": 10}, None

    if "حالة" in raw or "الصفقات المفتوحة" in raw:
        return {"action": "STATUS"}, None
    if "الرصيد" in raw or "الحساب" in raw:
        return {"action": "ACCOUNT"}, None
    if "إيقاف الناسخ" in raw:
        return {"action": "PAUSE"}, None
    if "استئناف الناسخ" in raw or "تشغيل الناسخ" in raw:
        return {"action": "RESUME"}, None
    if "إغلاق جميع" in raw:
        return {"action": "CLOSE_ALL"}, None
    if "إغلاق شراء" in raw:
        return {"action": "CLOSE_SIDE", "side": "BUY"}, None
    if "إغلاق بيع" in raw:
        return {"action": "CLOSE_SIDE", "side": "SELL"}, None
    if "تأمين الدخول" in raw or "نقل الاستوب للتعادل" in raw:
        return {"action": "PROTECT_ALL"}, None
    if "تعديل الاستوب" in raw or "تعديل وقف" in raw:
        nums = [float(x.replace(",", ".")) for x in parts if _is_number(x)]
        if nums:
            return {"action": "MODIFY_SL", "ticket": int(nums[0]) if len(nums)>1 else 0,
                    "price": nums[-1]}, None
    if "تعديل الهدف" in raw or "تعديل tp" in low:
        nums = [float(x.replace(",", ".")) for x in parts if _is_number(x)]
        if nums:
            return {"action": "MODIFY_TP", "ticket": int(nums[0]) if len(nums)>1 else 0,
                    "price": nums[-1]}, None
    if "إلغاء جميع المعلقات" in raw:
        return {"action": "CANCEL_PENDING_ALL"}, None
    if "إلغاء المعلق" in raw:
        nums = [int(float(x)) for x in parts if _is_number(x)]
        return {"action": "CANCEL_PENDING", "ticket": nums[0] if nums else 0}, None
    return None, "الأمر غير معروف. استخدم BUY/SELL أوامر الإدارة المعتمدة."


def _is_number(value):
    try:
        float(value)
        return True
    except ValueError:
        return False


def handle_update(update):
    msg = (update.get("message") or update.get("edited_message")
           or update.get("channel_post") or update.get("edited_channel_post") or {})
    chat = msg.get("chat", {})
    chat_id = str(chat.get("id", ""))
    text_in = msg.get("text", "").strip()
    if not chat_id or not text_in:
        return

    command = text_in.split()[0].split("@")[0].lower()
    if command in ("/start", "/help"):
        send_telegram(
            chat_id,
            "🏆 AZZAM_VIP\n"
            "تم تشغيل البوت واستقبال رسالتك بنجاح.\n\n"
            "أوامر التداول مسموحة فقط للمحادثات المصرح بها.\n"
            "أرسل الأوامر في المجموعة/القناة المرتبطة بعد إضافة البوت ومنحه الصلاحيات."
        )
        return

    if ALLOWED_CHAT and chat_id != ALLOWED_CHAT:
        send_telegram(chat_id, "غير مصرح لك باستخدام أوامر AZZAM_VIP في هذه المحادثة.")
        return

    payload, error = parse_command(text_in)
    if error:
        send_telegram(chat_id, error)
        return
    command_id = enqueue(chat_id, payload)
    send_telegram(chat_id, f"تم استلام الأمر #{command_id}، بانتظار تأكيد منصة MT5.")


@app.post("/telegram/webhook")
def telegram_webhook():
    expected = webhook_secret()
    supplied = request.headers.get("X-Telegram-Bot-Api-Secret-Token", "")
    if not expected or supplied != expected:
        return jsonify(ok=False), 403
    update = request.get_json(silent=True) or {}
    try:
        handle_update(update)
        return jsonify(ok=True)
    except Exception:
        app.logger.exception("Telegram webhook update handling failed")
        return jsonify(ok=False), 500


def register_webhook():
    """Register Telegram webhook and log a sanitized, actionable result."""
    if not TG_TOKEN:
        app.logger.error("Telegram setup: TELEGRAM_BOT_TOKEN is missing")
        return
    if not BRIDGE_TOKEN:
        app.logger.error("Telegram setup: BRIDGE_TOKEN is missing")
        return

    secret = webhook_secret()
    app.logger.info("Telegram setup: registering webhook at %s", WEBHOOK_URL)
    try:
        response = requests.post(
            BOT_API + "/setWebhook",
            json={
                "url": WEBHOOK_URL,
                "secret_token": secret,
                "allowed_updates": ["message", "edited_message", "channel_post", "edited_channel_post"],
                "drop_pending_updates": False,
            },
            timeout=20,
        )
        try:
            data = response.json()
        except ValueError:
            data = {}
        if response.ok and data.get("ok") is True:
            app.logger.info("Telegram setup: setWebhook succeeded")
        else:
            # Never log the request URL or bot token.
            description = str(data.get("description", "non-JSON Telegram response"))[:300]
            app.logger.error(
                "Telegram setup: setWebhook failed (HTTP %s): %s",
                response.status_code, description
            )
            return

        info_response = requests.get(BOT_API + "/getWebhookInfo", timeout=15)
        info = info_response.json() if info_response.ok else {}
        result = info.get("result", {}) if info.get("ok") else {}
        app.logger.info(
            "Telegram setup: webhook verification url_matches=%s pending_updates=%s last_error=%s",
            result.get("url") == WEBHOOK_URL,
            result.get("pending_update_count", "unknown"),
            str(result.get("last_error_message", ""))[:250] or "none",
        )
        me_response = requests.get(BOT_API + "/getMe", timeout=15)
        me_data = me_response.json() if me_response.ok else {}
        me = me_data.get("result", {}) if me_data.get("ok") else {}
        app.logger.info(
            "Telegram setup: authenticated bot username=%s id_present=%s",
            me.get("username", "unknown"),
            bool(me.get("id")),
        )
    except (requests.RequestException, ValueError) as exc:
        app.logger.error("Telegram setup: registration/verification network error: %s", type(exc).__name__)


@app.get("/")
def index():
    return jsonify(service="AZZAM_VIP", status="running", mode="telegram-webhook")


@app.get("/health")
def health():
    try:
        with db() as con:
            con.execute("SELECT 1").fetchone()
        return jsonify(ok=True, service="AZZAM_VIP", database=True)
    except Exception as exc:
        app.logger.exception("Health check failed")
        return jsonify(ok=False, error=str(exc)), 500


@app.get("/bridge/next")
@bridge_auth
def bridge_next():
    with db() as con:
        row = con.execute(
            "SELECT id,payload FROM commands WHERE status='queued' ORDER BY id LIMIT 1"
        ).fetchone()
        if row is None:
            return jsonify(ok=True, command=None)
        con.execute("UPDATE commands SET status='sent' WHERE id=?", (row["id"],))
        con.commit()
        payload = json.loads(row["payload"])
        # Flatten payload so the MT5 receiver can read action/fields at command root.
        command = {"id": row["id"], **payload}
        return jsonify(ok=True, command=command)


@app.post("/bridge/result")
@bridge_auth
def bridge_result():
    data = request.get_json(silent=True) or {}
    command_id = data.get("id")
    result = data.get("result")
    if not isinstance(command_id, int) or result is None:
        return jsonify(ok=False, error="id and result are required"), 400
    with db() as con:
        row = con.execute("SELECT chat_id FROM commands WHERE id=?", (command_id,)).fetchone()
        if row is None:
            return jsonify(ok=False, error="command_not_found"), 404
        con.execute("UPDATE commands SET status='completed',result=? WHERE id=?",
                    (json.dumps(result, ensure_ascii=False), command_id))
        con.commit()
    message = result.get("message", "تم استلام نتيجة MT5.") if isinstance(result, dict) else str(result)
    send_telegram(row["chat_id"], message)
    return jsonify(ok=True)


@app.get("/bridge/status")
@bridge_auth
def bridge_status():
    with db() as con:
        rows = con.execute("SELECT status,COUNT(*) AS n FROM commands GROUP BY status").fetchall()
    return jsonify(ok=True, counts={r["status"]:r["n"] for r in rows})


init_db()
register_webhook()
