import hashlib
import json
import os
import re
import sqlite3
import time
import threading
from datetime import datetime, timedelta, timezone
from functools import wraps
from pathlib import Path

import requests
from flask import Flask, jsonify, request

app = Flask(__name__)
app.logger.setLevel("INFO")  # Ensure webhook setup diagnostics are visible in Render logs.
DB_PATH = os.getenv("DATABASE_PATH", "azzam_vip.sqlite3")
BRIDGE_TOKEN = os.getenv("BRIDGE_TOKEN", "")
MT5_ALLOWED_LOGIN = int(os.getenv("MT5_ALLOWED_LOGIN", "28913824"))
MT5_ALLOWED_SERVER = os.getenv("MT5_ALLOWED_SERVER", "Weltrade-Real").strip()
TG_TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "")
ALLOWED_CHAT = str(os.getenv("TELEGRAM_ALLOWED_CHAT_ID", "")).strip()
REPORT_CHANNEL = str(os.getenv("TELEGRAM_CHANNEL_ID", "-1001616457895")).strip()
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
        con.execute("""CREATE TABLE IF NOT EXISTS processed_messages (
            chat_id TEXT NOT NULL,
            message_id INTEGER NOT NULL,
            processed_at INTEGER NOT NULL,
            PRIMARY KEY(chat_id, message_id)
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS closed_trades (
            deal_ticket TEXT PRIMARY KEY,
            position_ticket TEXT NOT NULL,
            side TEXT NOT NULL,
            entry_price REAL NOT NULL,
            close_price REAL NOT NULL,
            volume REAL NOT NULL,
            profit REAL NOT NULL,
            points REAL NOT NULL,
            reason TEXT NOT NULL,
            closed_at INTEGER NOT NULL,
            day_key TEXT NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS daily_reports (
            day_key TEXT PRIMARY KEY,
            sent_at INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS weekly_reports (
            week_key TEXT PRIMARY KEY,
            sent_at INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS monthly_reports (
            month_key TEXT PRIMARY KEY,
            sent_at INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS trade_sequences (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS trade_sequence_positions (
            trade_seq INTEGER PRIMARY KEY,
            position_ticket TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS trade_serial_counter (
            id INTEGER PRIMARY KEY CHECK(id=1),
            next_seq INTEGER NOT NULL
        )""")
        con.execute("""CREATE TABLE IF NOT EXISTS trade_sequence_chats (
            trade_seq INTEGER PRIMARY KEY,
            chat_id TEXT NOT NULL,
            created_at INTEGER NOT NULL
        )""")
        con.execute("INSERT OR IGNORE INTO trade_serial_counter(id,next_seq) VALUES(1,0)")
        con.commit()


def bridge_auth(fn):
    @wraps(fn)
    def wrapped(*args, **kwargs):
        supplied = request.headers.get("Authorization", "")
        if not BRIDGE_TOKEN or supplied != f"Bearer {BRIDGE_TOKEN}":
            return jsonify(ok=False, error="unauthorized"), 401
        return fn(*args, **kwargs)
    return wrapped


def send_telegram(chat_id, text, reply_markup=None):
    if not BOT_API:
        return False
    try:
        payload = {"chat_id": chat_id, "text": text}
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        response = requests.post(
            BOT_API + "/sendMessage",
            json=payload,
            timeout=10,
        )
        response.raise_for_status()
        return True
    except requests.RequestException as exc:
        status = exc.response.status_code if exc.response is not None else "network"
        detail = ""
        if exc.response is not None:
            detail = (exc.response.text or "")[:300]
        app.logger.error("Telegram sendMessage failed (status=%s, detail=%s)", status, detail)
        return False


def enqueue(chat_id, payload):
    with db() as con:
        if payload.get("action") in {"OPEN", "OPEN_MARKET", "PENDING_BUY", "PENDING_SELL"}:
            con.execute("UPDATE trade_serial_counter SET next_seq=next_seq+1 WHERE id=1")
            sequence = con.execute(
                "SELECT next_seq FROM trade_serial_counter WHERE id=1"
            ).fetchone()["next_seq"]
            payload = dict(payload)
            payload["trade_seq"] = int(sequence)
            con.execute(
                "INSERT OR REPLACE INTO trade_sequence_chats(trade_seq,chat_id,created_at) VALUES(?,?,?)",
                (int(sequence), str(chat_id), int(time.time()))
            )
        elif payload.get("action") in {"CLOSE_TICKET", "MODIFY_SL", "MODIFY_TP", "MOVE_STOP", "PROTECT_ALL"}:
            sequence = int(payload.get("ticket", 0) or 0)
            if sequence > 0:
                mapped = con.execute(
                    "SELECT position_ticket FROM trade_sequence_positions WHERE trade_seq=?",
                    (sequence,)
                ).fetchone()
                if mapped:
                    payload = dict(payload)
                    payload["ticket"] = int(mapped["position_ticket"])
                else:
                    payload = dict(payload)
                    payload["ticket"] = -1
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
    nums = []
    for token in parts:
        cleaned = token.replace(":", "").strip().replace(",", ".")
        if _is_number(cleaned):
            nums.append(float(cleaned))

    slash = parts[0].split("@")[0].lower() if parts else ""
    aliases = {
        "/status": {"action": "STATUS"},
        "/pause": {"action": "PAUSE"},
        "/resume": {"action": "RESUME"},
        "/account": {"action": "ACCOUNT"},
        "/balance": {"action": "ACCOUNT"},
        "/report": {"action": "REPORT"},
        "/points": {"action": "POINTS"},
        "/totalpoints": {"action": "POINTS"},
        "/closeall": {"action": "CLOSE_ALL"},
        "/close_buy": {"action": "CLOSE_SIDE", "side": "BUY"},
        "/close_sell": {"action": "CLOSE_SIDE", "side": "SELL"},
        "/protect": {"action": "PROTECT_ALL"},
        "/cancelpending": {"action": "CANCEL_PENDING_ALL"},
    }
    if slash in aliases:
        return aliases[slash], None

    # Structured signal format: direction + entry + TP(s) + SL.
    if "صفقة" in raw and ("شراء" in raw or "بيع" in raw):
        direction = "BUY" if "شراء" in raw else "SELL"
        values = {}
        label_sets = {
            "entry": ("الدخول", "دخول", "entry"),
            "tp1": ("الهدف الأول", "هدف أول", "tp1"),
            "tp2": ("الهدف الثاني", "هدف ثاني", "tp2"),
            "tp3": ("الهدف الثالث", "هدف ثالث", "tp3"),
            "tp": ("هدفك", "الهدف النهائي", "الهدف", "take profit"),
            "sl": ("استوبك", "الاستوب", "وقف الخسارة", "ستوب", "stop loss", "sl"),
        }
        for key, labels in label_sets.items():
            for label in labels:
                match = re.search(rf"{re.escape(label)}\s*[:：]?\s*(-?\d+(?:[.,]\d+)?)", raw, re.IGNORECASE)
                if match:
                    values[key] = float(match.group(1).replace(",", "."))
                    break
        multi_keys = ("tp1", "tp2", "tp3")
        has_multi = any(key in values for key in multi_keys)
        if has_multi and not all(key in values for key in multi_keys):
            return None, "الصفقة متعددة الأهداف تحتاج الهدف الأول والثاني والثالث جميعاً."
        if has_multi:
            values["tp"] = values["tp3"]
        if not all(k in values for k in ("entry", "tp", "sl")):
            return None, "الإشارة ناقصة. أرسل الدخول والهدف والاستوب."
        if min(values["entry"], values["tp"], values["sl"]) <= 0:
            return None, "الأسعار يجب أن تكون أكبر من صفر."
        if direction == "BUY":
            if not (values["sl"] < values["entry"] < values["tp"]):
                return None, "إشارة الشراء غير صحيحة: الاستوب < الدخول < الهدف."
            if has_multi and not (values["entry"] < values["tp1"] < values["tp2"] < values["tp3"]):
                return None, "ترتيب أهداف الشراء يجب أن يكون: الدخول < الهدف الأول < الثاني < الثالث."
        else:
            if not (values["tp"] < values["entry"] < values["sl"]):
                return None, "إشارة البيع غير صحيحة: الهدف < الدخول < الاستوب."
            if has_multi and not (values["tp3"] < values["tp2"] < values["tp1"] < values["entry"]):
                return None, "ترتيب أهداف البيع يجب أن يكون: الثالث < الثاني < الأول < الدخول."
        payload = {"action": "OPEN", "side": direction, "symbol": "XAUUSD",
                   "entry": values["entry"], "tp": values["tp"], "sl": values["sl"]}
        if has_multi:
            payload.update({"tp1": values["tp1"], "tp2": values["tp2"], "tp3": values["tp3"]})
        return payload, None

    if "النتائج المحققة الآن" in raw:
        return {"action": "RESULTS_NOW"}, None

    if "إجمالي النقاط" in raw or "مجموع النقاط" in raw or "النقاط المحققة" in raw:
        return {"action": "POINTS"}, None

    # Direct exit and profit-lock commands.
    if "خروج مباشر" in raw:
        if nums:
            return {"action": "CLOSE_TICKET", "ticket": int(nums[0])}, None
        return {"action": "CLOSE_ALL"}, None

    if "حجز أرباح" in raw or "حجز ارباح" in raw or "حجز الربح" in raw:
        if not nums:
            return None, "أرسل مستوى السعر لحجز الأرباح."
        specific = "للصفقة" in raw and len(nums) >= 2
        return {"action": "MODIFY_SL",
                "ticket": int(nums[0]) if specific else 0,
                "price": nums[-1]}, None

    if "استوب جميع الصفقات" in raw or "الاستوب لجميع الصفقات" in raw:
        if not nums:
            return None, "أرسل سعر الاستوب المطلوب."
        return {"action": "MODIFY_SL", "ticket": 0, "price": nums[-1]}, None
    if "هدف جميع الصفقات" in raw or "الهدف لجميع الصفقات" in raw:
        if not nums:
            return None, "أرسل سعر الهدف المطلوب."
        return {"action": "MODIFY_TP", "ticket": 0, "price": nums[-1]}, None

    # Closing and account controls.
    if "حالة" in raw or "الصفقات المفتوحة" in raw:
        return {"action": "STATUS"}, None
    if "تقرير" in raw or "كشف حساب" in raw:
        return {"action": "REPORT"}, None
    if "الرصيد" in raw or "الحساب" in raw:
        return {"action": "ACCOUNT"}, None
    if "إيقاف الناسخ" in raw or "إيقاف التداول" in raw:
        return {"action": "PAUSE"}, None
    if "استئناف الناسخ" in raw or "تشغيل الناسخ" in raw:
        return {"action": "RESUME"}, None
    if "إغلاق جميع" in raw or "إغلاق الكل" in raw:
        return {"action": "CLOSE_ALL"}, None
    if "إغلاق شراء" in raw or "إغلاق صفقات الشراء" in raw or "إغلاق جميع صفقات الشراء" in raw:
        return {"action": "CLOSE_SIDE", "side": "BUY"}, None
    if "إغلاق بيع" in raw or "إغلاق صفقات البيع" in raw or "إغلاق جميع صفقات البيع" in raw:
        return {"action": "CLOSE_SIDE", "side": "SELL"}, None
    if "إغلاق صفقة" in raw or "إغلاق تذكرة" in raw or "close ticket" in low:
        if not nums:
            return None, "أرسل رقم تذكرة الصفقة بعد أمر الإغلاق."
        return {"action": "CLOSE_TICKET", "ticket": int(nums[0])}, None

    if "تأمين جميع الصفقات" in raw or "حماية جميع" in raw or "تأمين الدخول" in raw or "نقل الاستوب للتعادل" in raw:
        return {"action": "PROTECT_ALL"}, None
    if "تأمين الصفقة" in raw:
        if not nums:
            return None, "أرسل رقم الصفقة المطلوب تأمينها."
        return {"action": "PROTECT_ALL", "ticket": int(nums[0])}, None
    if "نقل الاستوب" in raw or "تحريك الاستوب" in raw or "move stop" in low:
        ticket = int(nums[0]) if len(nums) > 1 else 0
        price = nums[-1] if nums else 0
        return {"action": "MOVE_STOP", "ticket": ticket, "price": price}, None
    if "تعديل الاستوب" in raw or "تعديل وقف" in raw:
        if not nums:
            return None, "أرسل سعر الاستوب، ويمكن إضافة رقم التذكرة."
        return {"action": "MODIFY_SL", "ticket": int(nums[0]) if len(nums) > 1 else 0,
                "price": nums[-1]}, None
    if "تعديل الهدف" in raw or "تعديل tp" in low:
        if not nums:
            return None, "أرسل سعر الهدف، ويمكن إضافة رقم التذكرة."
        return {"action": "MODIFY_TP", "ticket": int(nums[0]) if len(nums) > 1 else 0,
                "price": nums[-1]}, None

    if ("إلغاء جميع المعلقات" in raw or "إلغاء كل المعلقات" in raw
            or "إلغاء جميع الأوامر المعلقة" in raw or "إلغاء كل الأوامر المعلقة" in raw):
        return {"action": "CANCEL_PENDING_ALL"}, None
    if "إلغاء المعلق" in raw or "حذف المعلق" in raw:
        return {"action": "CANCEL_PENDING", "ticket": int(nums[0]) if nums else 0}, None

    # Pending order command: معلق شراء lot entry sl tp.
    if "معلق" in raw and ("شراء" in raw or "بيع" in raw):
        if len(nums) < 4:
            return None, "صيغة المعلق: معلق شراء [اللوت] [الدخول] [SL] [TP]."
        direction = "BUY" if "شراء" in raw else "SELL"
        lot, entry, stop, target = nums[:4]
        return {"action": "PENDING_BUY" if direction == "BUY" else "PENDING_SELL",
                "side": direction, "lot": lot, "entry": entry, "sl": stop, "tp": target}, None

    # Market commands, with optional explicit stop and target.
    if parts and parts[0].upper() in ("BUY", "SELL", "شراء", "بيع"):
        direction = "BUY" if parts[0].upper() in ("BUY", "شراء") else "SELL"
        is_direct = "مباشر" in raw or len(nums) <= 1
        if is_direct:
            lot = nums[0] if nums else 0.01
            if len(nums) >= 3:
                return {"action": "OPEN_MARKET", "side": direction, "lot": lot,
                        "sl": nums[1], "tp": nums[2], "tp_distance": 10.0, "sl_distance": 10.0}, None
            return {"action": "OPEN_MARKET", "side": direction, "lot": lot,
                    "tp_distance": 10.0, "sl_distance": 10.0}, None
        if len(nums) >= 3:
            lot, stop, target = nums[:3]
            return {"action": "OPEN_MARKET", "side": direction, "lot": lot,
                    "sl": stop, "tp": target, "tp_distance": 10.0, "sl_distance": 10.0}, None
        return None, "الصيغة: شراء مباشر [اللوت] أو شراء [اللوت] [SL] [TP]."

    if "دخول مباشر" in raw or "مباشر" in raw:
        direction = "BUY" if ("شراء" in raw or "buy" in low) else "SELL"
        lot = nums[0] if nums else 0.01
        return {"action": "OPEN_MARKET", "side": direction, "lot": lot,
                "tp_distance": 10.0, "sl_distance": 10.0}, None

    return None, "الأمر غير معروف. راجع /help أو أرسل أمراً بصيغة شراء/بيع واضحة."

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
        private_keyboard = None
        if chat.get("type") == "private":
            private_keyboard = {
                "keyboard": [[{"text": "📊 النتائج المحققة الآن"}]],
                "resize_keyboard": True,
                "is_persistent": True,
            }
        send_telegram(
            chat_id,
            "🏆 AZZAM_VIP — قائمة الأوامر\n\n"
            "📊 استخدم زر النتائج المحققة الآن لعرض ملخص نتائج اليوم.\n\n"
            "فتح مباشر: شراء مباشر [اللوت] | بيع مباشر [اللوت]\n"
            "فتح بسعر السوق: شراء [اللوت] [SL] [TP] | بيع [اللوت] [SL] [TP]\n"
            "إشارة: صفقة شراء/بيع + الدخول + الهدف + الاستوب\n"
            "معلق: معلق شراء/بيع [اللوت] [الدخول] [SL] [TP]\n\n"
            "إدارة: حالة | رصيد | تقرير | تأمين الدخول\n"
            "تعديل الاستوب [رقم التذكرة اختياري] [السعر]\n"
            "تعديل الهدف [رقم التذكرة اختياري] [السعر]\n"
            "إغلاق صفقة [التذكرة] | إغلاق جميع | إغلاق شراء | إغلاق بيع\n"
            "إلغاء المعلق [التذكرة] | إلغاء جميع المعلقات\n"
            "إيقاف الناسخ | استئناف الناسخ\n\n"
            "يشترط اتصال MT5 وتفعيل التداول الحقيقي في إعدادات الإكسبرت.",
            reply_markup=private_keyboard,
        )
        return

    # Allow the designated owner to operate the bot in their private chat.
    # Keep the configured operator chat and report channel behavior unchanged.
    authorized_chats = {value for value in (ALLOWED_CHAT, REPORT_CHANNEL) if value}
    sender_id = str((msg.get("from") or {}).get("id", ""))
    is_owner_private_chat = chat.get("type") == "private" and sender_id == "8390954289"
    if authorized_chats and chat_id not in authorized_chats and not is_owner_private_chat:
        send_telegram(chat_id, "غير مصرح لك باستخدام أوامر AZZAM_VIP في هذه المحادثة.")
        return

    payload, error = parse_command(text_in)
    if not error and payload and payload.get("action") == "RESULTS_NOW":
        # Ask the connected MT5 terminal for a fresh account-wide history scan.
        command_id = enqueue(chat_id, {"action": "SYNC_RESULTS"})
        send_telegram(chat_id, f"⏳ جارٍ قراءة رصيد الحساب وسجل الصفقات المغلقة مباشرة من MT5... (طلب #{command_id})")
        return
    if not error and payload and payload.get("action") == "POINTS":
        send_telegram(chat_id, realized_points_message())
        return
    if error:
        command_words = ("شراء", "بيع", "صفقة", "معلق", "استوب", "الاستوب",
                         "هدف", "الهدف", "حجز", "تأمين", "خروج", "إغلاق",
                         "إلغاء", "حالة", "رصيد", "الحساب", "تقرير",
                         "النتائج المحققة الآن", "إيقاف الناسخ", "استئناف الناسخ")
        if any(word in text_in for word in command_words):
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
    update_id = update.get("update_id")
    try:
        # Telegram may redeliver the same update. Claim it atomically before
        # any reply or command enqueue so duplicate deliveries become no-ops.
        if isinstance(update_id, int):
            with db() as con:
                cur = con.execute(
                    "INSERT OR IGNORE INTO updates(update_id) VALUES(?)",
                    (update_id,)
                )
                con.commit()
                if cur.rowcount == 0:
                    return jsonify(ok=True, duplicate=True)
        # Telegram can issue a new update_id when the same channel/message is
        # edited. Never execute a trading command twice for one message_id.
        msg = (update.get("message") or update.get("edited_message")
               or update.get("channel_post") or update.get("edited_channel_post") or {})
        chat_id = str((msg.get("chat") or {}).get("id", ""))
        message_id = msg.get("message_id")
        if chat_id and isinstance(message_id, int):
            with db() as con:
                cur = con.execute(
                    "INSERT OR IGNORE INTO processed_messages(chat_id,message_id,processed_at) VALUES(?,?,?)",
                    (chat_id, message_id, int(time.time()))
                )
                con.commit()
                if cur.rowcount == 0:
                    return jsonify(ok=True, duplicate_message=True)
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
        # Serialize pollers so one queued command cannot be handed to two EAs.
        con.execute("BEGIN IMMEDIATE")
        row = con.execute(
            "SELECT id,payload FROM commands WHERE status='queued' ORDER BY id LIMIT 1"
        ).fetchone()
        if row is None:
            con.commit()
            return jsonify(ok=True, command=None)
        con.execute("UPDATE commands SET status='sent' WHERE id=? AND status='queued'", (row["id"],))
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
        row = con.execute("SELECT chat_id,status FROM commands WHERE id=?", (command_id,)).fetchone()
        if row is None:
            return jsonify(ok=False, error="command_not_found"), 404
        if row["status"] == "completed":
            return jsonify(ok=True, duplicate=True)
        con.execute("UPDATE commands SET status='completed',result=? WHERE id=? AND status!='completed'",
                    (json.dumps(result, ensure_ascii=False), command_id))
        con.commit()
    message = result.get("message", "تم استلام نتيجة MT5.") if isinstance(result, dict) else str(result)
    sent = send_telegram(row["chat_id"], message)
    if not sent:
        app.logger.error("MT5 command result stored but Telegram notification failed (command_id=%s)", command_id)
    return jsonify(ok=True, sent=sent)


@app.post("/bridge/trade-opened")
@bridge_auth
def bridge_trade_opened():
    data = request.get_json(silent=True) or {}
    try:
        sequence = int(data["trade_seq"])
        position_ticket = int(data["position_ticket"])
        if sequence <= 0 or position_ticket <= 0:
            raise ValueError("invalid trade identifiers")
    except (KeyError, TypeError, ValueError, OverflowError):
        return jsonify(ok=False, error="invalid_trade_fields"), 400
    with db() as con:
        con.execute(
            """INSERT INTO trade_sequence_positions(trade_seq,position_ticket,updated_at)
               VALUES(?,?,?) ON CONFLICT(trade_seq) DO UPDATE SET
               position_ticket=excluded.position_ticket,updated_at=excluded.updated_at""",
            (sequence, str(position_ticket), int(time.time()))
        )
        con.commit()
    return jsonify(ok=True, trade_seq=sequence)


@app.post("/bridge/trade-activated")
@bridge_auth
def bridge_trade_activated():
    data = request.get_json(silent=True) or {}
    try:
        sequence = int(data["trade_seq"])
        order_ticket = int(data.get("order_ticket", 0))
        position_ticket = int(data["position_ticket"])
        if sequence <= 0 or position_ticket <= 0:
            raise ValueError("invalid activation identifiers")
    except (KeyError, TypeError, ValueError, OverflowError):
        return jsonify(ok=False, error="invalid_activation_fields"), 400
    with db() as con:
        con.execute(
            """INSERT INTO trade_sequence_positions(trade_seq,position_ticket,updated_at)
               VALUES(?,?,?) ON CONFLICT(trade_seq) DO UPDATE SET
               position_ticket=excluded.position_ticket,updated_at=excluded.updated_at""",
            (sequence, str(position_ticket), int(time.time()))
        )
        con.commit()
    message = (
        "تم تفعيل الصفقة بنجاح ✅\n"
        f"🆔: {sequence}"
    )
    with db() as con:
        recipient = con.execute(
            "SELECT chat_id FROM trade_sequence_chats WHERE trade_seq=?",
            (sequence,)
        ).fetchone()
    target_chat = str(recipient["chat_id"]) if recipient else ALLOWED_CHAT
    sent = send_telegram(target_chat, message) if target_chat else False
    if not sent:
        app.logger.error(
            "Pending activation Telegram notification failed (trade_seq=%s, target_chat_present=%s)",
            sequence, bool(target_chat)
        )
    return jsonify(ok=True, sent=sent, trade_seq=sequence, order_ticket=order_ticket)


@app.post("/bridge/trade-closed")
@bridge_auth
def bridge_trade_closed():
    data = request.get_json(silent=True) or {}
    required = ("deal_ticket", "position_ticket", "side", "entry_price",
                "close_price", "volume", "profit", "points", "reason", "closed_at",
                "account_login", "account_server")
    if any(key not in data for key in required):
        return jsonify(ok=False, error="missing_trade_fields"), 400
    try:
        deal_ticket = str(int(data["deal_ticket"]))
        position_ticket = str(int(data["position_ticket"]))
        side = str(data["side"]).upper()
        if side not in ("BUY", "SELL"):
            raise ValueError("invalid side")
        entry_price = float(data["entry_price"])
        close_price = float(data["close_price"])
        volume = float(data["volume"])
        profit = float(data["profit"])
        points = float(data["points"])
        closed_at = int(data["closed_at"])
        reason = str(data["reason"])[:24]
        account_login = int(data["account_login"])
        account_server = str(data["account_server"]).strip()
        if account_login != MT5_ALLOWED_LOGIN or account_server != MT5_ALLOWED_SERVER:
            return jsonify(ok=False, error="account_mismatch"), 403
        if volume <= 0 or entry_price <= 0 or close_price <= 0:
            raise ValueError("invalid trade values")
    except (TypeError, ValueError, OverflowError):
        return jsonify(ok=False, error="invalid_trade_fields"), 400

    day_key = datetime.fromtimestamp(closed_at, timezone.utc).astimezone(
        timezone(timedelta(hours=3))).date().isoformat()
    with db() as con:
        cur = con.execute(
            """INSERT OR IGNORE INTO closed_trades
            (deal_ticket,position_ticket,side,entry_price,close_price,volume,
             profit,points,reason,closed_at,day_key)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)""",
            (deal_ticket, position_ticket, side, entry_price, close_price,
             volume, profit, points, reason, closed_at, day_key))
        inserted = cur.rowcount == 1
        con.commit()

    if inserted and ALLOWED_CHAT:
        icon = "🟢" if profit >= 0 else "🔴"
        outcome = "هدف" if reason == "TP" else ("استوب" if reason == "SL" else "إغلاق")
        with db() as con:
            mapped = con.execute(
                "SELECT trade_seq FROM trade_sequence_positions WHERE position_ticket=?",
                (position_ticket,)
            ).fetchone()
        serial_text = f"الصفقة رقم 🆔: {mapped['trade_seq']}\n" if mapped else ""
        message = (
            f"{icon} تم تحقيق الهدف بنجاح ✅\n" if reason == "TP" else f"{icon} تم إغلاق الصفقة — {outcome}\n"
            f"{serial_text}"
            f"📈 النقاط: {points:+.0f}\n"
            f"💰 النتيجة: {profit:+.2f}$"
        )
        send_telegram(ALLOWED_CHAT, message)
    return jsonify(ok=True, inserted=inserted)



@app.post("/bridge/history-sync-complete")
@bridge_auth
def bridge_history_sync_complete():
    data = request.get_json(silent=True) or {}
    try:
        command_id = int(data.get("id", 0))
    except (TypeError, ValueError, OverflowError):
        return jsonify(ok=False, error="invalid_command_id"), 400
    with db() as con:
        row = con.execute("SELECT chat_id,payload FROM commands WHERE id=?", (command_id,)).fetchone()
    if row is None:
        return jsonify(ok=False, error="command_not_found"), 404
    try:
        payload = json.loads(row["payload"])
    except (TypeError, ValueError):
        payload = {}
    if payload.get("action") != "SYNC_RESULTS":
        return jsonify(ok=False, error="not_a_results_sync"), 400
    report = realized_results_now_message()
    # Deliver the report to the same chat that requested it (private chat or channel).
    target_chat = str(row["chat_id"])
    sent = send_telegram(target_chat, report)
    if not sent:
        send_telegram(target_chat, "اكتملت قراءة سجل MT5، لكن تعذر إرسال تقرير النتائج إلى هذه المحادثة.")
    with db() as con:
        con.execute("UPDATE commands SET status='completed',result=? WHERE id=?",
                    (json.dumps({"history_sync": True, "sent": sent}), command_id))
        con.commit()
    return jsonify(ok=True, sent=sent)

def _group_position_rows(rows):
    # MT5 can report several exit deals for one position (partial closes).
    # The report counts the position once and sums all its realized components.
    grouped = {}
    for row in rows:
        key = str(row["position_ticket"])
        if key not in grouped:
            grouped[key] = {
                "position_ticket": key,
                "side": row["side"],
                "profit": 0.0,
                "points": 0.0,
            }
        grouped[key]["profit"] += float(row["profit"])
        grouped[key]["points"] += float(row["points"])
    return list(grouped.values())


def _report_metrics(rows):
    rows = _group_position_rows(rows)
    total = len(rows)
    wins = sum(1 for row in rows if float(row["profit"]) > 0)
    losses = sum(1 for row in rows if float(row["profit"]) < 0)
    gross_profit = sum(float(row["profit"]) for row in rows if float(row["profit"]) > 0)
    gross_loss = abs(sum(float(row["profit"]) for row in rows if float(row["profit"]) < 0))
    net = gross_profit - gross_loss
    positive_points = sum(max(0.0, float(row["points"])) for row in rows)
    negative_points = sum(abs(min(0.0, float(row["points"]))) for row in rows)
    net_points = positive_points - negative_points
    buys = sum(1 for row in rows if row["side"] == "BUY")
    sells = total - buys
    rate = (wins / total * 100) if total else 0.0
    return total, wins, losses, gross_profit, gross_loss, net, positive_points, negative_points, net_points, buys, sells, rate


def _report_message(title, period, rows):
    (total, wins, losses, gross_profit, gross_loss, net, positive_points,
     negative_points, net_points, buys, sells, rate) = _report_metrics(rows)
    best = max(rows, key=lambda row: float(row["profit"])) if rows else None
    worst = min(rows, key=lambda row: float(row["profit"])) if rows else None
    lines = [
        "👑 آًسًــــــطوُرة«♕»آلَمِــــجَآلَ",
        "",
        title,
        "",
        "📅 " + period,
        "",
        "━━━━━━━━━━━━━━",
        "",
        f"🟢 نقاط الربح: {positive_points:.1f}",
        "",
        f"🔴 نقاط الخسارة: {negative_points:.1f}",
        "",
        f"🏆 صافي النقاط: {net_points:+.1f}",
        "",
        f"💰 إجمالي الأرباح: {gross_profit:.2f}$",
        "",
        f"💸 إجمالي الخسائر: {gross_loss:.2f}$",
        "",
        f"💎 صافي النتيجة: {net:+.2f}$",
        "",
        "━━━━━━━━━━━━━━",
        "",
        f"📌 إجمالي الصفقات: {total}",
        "",
        f"✅ الصفقات الرابحة: {wins}",
        "",
        f"❌ الصفقات الخاسرة: {losses}",
        "",
        f"🎯 نسبة النجاح: {rate:.1f}%",
        "",
        f"🟢 صفقات الشراء: {buys}",
        "",
        f"🔴 صفقات البيع: {sells}",
    ]
    if best:
        lines += ["", "━━━━━━━━━━━━━━", "",
                  f"🥇 أفضل صفقة: {float(best['profit']):+.2f}$",
                  f"📉 أضعف صفقة: {float(worst['profit']):+.2f}$"]
    if not total:
        lines += ["", "لا توجد صفقات مغلقة مسجلة خلال هذه الفترة."]
    lines += ["", "👑 أسطورة المجال… الانضباط يصنع النتائج."]
    return "\n".join(lines)


def send_daily_report(day_key):
    with db() as con:
        if con.execute("SELECT 1 FROM daily_reports WHERE day_key=?", (day_key,)).fetchone():
            return
        rows = con.execute(
            """SELECT side,profit,points,position_ticket FROM closed_trades
               WHERE day_key=? ORDER BY closed_at""", (day_key,)
        ).fetchall()
        if not ALLOWED_CHAT:
            app.logger.error("Daily report skipped: TELEGRAM_ALLOWED_CHAT_ID is missing")
            return
        report_date = datetime.strptime(day_key, "%Y-%m-%d")
        weekday_names = ("الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت", "الأحد")
        message = _report_message(f"📊 جرد نتائج يوم {weekday_names[report_date.weekday()]}",
                                  report_date.strftime("%Y/%m/%d"), rows)
        if not send_telegram(ALLOWED_CHAT, message):
            app.logger.error("Daily report send failed for %s", day_key)
            return
        con.execute("INSERT OR IGNORE INTO daily_reports(day_key,sent_at) VALUES(?,?)",
                    (day_key, int(time.time())))
        con.commit()



def realized_results_now_message():
    # Today-only report (Yemen/Sanaa UTC+3), including manual and EA closes.
    tz = timezone(timedelta(hours=3))
    today = datetime.now(tz).date().isoformat()
    with db() as con:
        rows = con.execute(
            """SELECT side,profit,points,position_ticket FROM closed_trades
               WHERE day_key=? ORDER BY closed_at""",
            (today,)
        ).fetchall()
    return _report_message(
        "📊 النتائج المحققة الآن",
        "نتائج اليوم — جميع الصفقات المغلقة",
        rows
    )

def realized_points_message():
    with db() as con:
        row = con.execute(
            """SELECT COUNT(*) AS trades, COALESCE(SUM(points),0) AS points,
                      COALESCE(SUM(profit),0) AS profit,
                      SUM(CASE WHEN profit>0 THEN 1 ELSE 0 END) AS wins,
                      SUM(CASE WHEN profit<0 THEN 1 ELSE 0 END) AS losses
               FROM closed_trades"""
        ).fetchone()
    return (
        "📊 إجمالي النقاط المحققة — AZZAM_VIP\\n"
        f"📈 صافي النقاط: {row['points']:+.1f}\\n"
        f"💰 صافي النتيجة: {row['profit']:+.2f}$\\n"
        f"🔢 الصفقات المغلقة: {row['trades']}\\n"
        f"✅ رابحة: {row['wins'] or 0} | ❌ خاسرة: {row['losses'] or 0}\\n"
        "المجموع محسوب من الصفقات المغلقة المسجلة فقط."
    )


def send_weekly_report(now=None):
    tz = timezone(timedelta(hours=3))
    now = now or datetime.now(tz)
    week_start = now.date() - timedelta(days=now.weekday() + 7)
    week_end = week_start + timedelta(days=7)
    start_ts = int(datetime.combine(week_start, datetime.min.time(), tzinfo=tz).timestamp())
    end_ts = int(datetime.combine(week_end, datetime.min.time(), tzinfo=tz).timestamp())
    week_key = week_start.isoformat()
    with db() as con:
        if con.execute("SELECT 1 FROM weekly_reports WHERE week_key=?", (week_key,)).fetchone():
            return
        rows = con.execute(
            """SELECT side,profit,points,position_ticket FROM closed_trades
               WHERE closed_at>=? AND closed_at<? ORDER BY closed_at""",
            (start_ts, end_ts)
        ).fetchall()
        if not ALLOWED_CHAT:
            app.logger.error("Weekly report skipped: TELEGRAM_ALLOWED_CHAT_ID is missing")
            return
        period = f"من {week_start.strftime('%Y/%m/%d')} إلى {(week_end - timedelta(days=1)).strftime('%Y/%m/%d')}"
        message = _report_message("📚 الجرد الأسبوعي لنتائج التداول", period, rows)
        if not send_telegram(ALLOWED_CHAT, message):
            app.logger.error("Weekly report send failed for %s", week_key)
            return
        con.execute("INSERT OR IGNORE INTO weekly_reports(week_key,sent_at) VALUES(?,?)",
                    (week_key, int(time.time())))
        con.commit()


def send_monthly_report(now=None):
    tz = timezone(timedelta(hours=3))
    now = now or datetime.now(tz)
    first_this_month = now.date().replace(day=1)
    last_month_end = first_this_month
    last_month_start = (first_this_month - timedelta(days=1)).replace(day=1)
    start_ts = int(datetime.combine(last_month_start, datetime.min.time(), tzinfo=tz).timestamp())
    end_ts = int(datetime.combine(last_month_end, datetime.min.time(), tzinfo=tz).timestamp())
    month_key = last_month_start.strftime("%Y-%m")
    with db() as con:
        if con.execute("SELECT 1 FROM monthly_reports WHERE month_key=?", (month_key,)).fetchone():
            return
        rows = con.execute(
            """SELECT side,profit,points,position_ticket FROM closed_trades
               WHERE closed_at>=? AND closed_at<? ORDER BY closed_at""",
            (start_ts, end_ts)
        ).fetchall()
        if not ALLOWED_CHAT:
            app.logger.error("Monthly report skipped: TELEGRAM_ALLOWED_CHAT_ID is missing")
            return
        period = f"{last_month_start.strftime('%Y/%m/%d')} إلى {(last_month_end - timedelta(days=1)).strftime('%Y/%m/%d')}"
        message = _report_message("🏆 الجرد الشهري وحصاد الأداء", period, rows)
        if not send_telegram(ALLOWED_CHAT, message):
            app.logger.error("Monthly report send failed for %s", month_key)
            return
        con.execute("INSERT OR IGNORE INTO monthly_reports(month_key,sent_at) VALUES(?,?)",
                    (month_key, int(time.time())))
        con.commit()


def daily_report_loop():
    while True:
        now = datetime.now(timezone(timedelta(hours=3)))
        if now.hour == 23 and now.minute >= 59:
            try:
                send_daily_report(now.date().isoformat())
            except Exception:
                app.logger.exception("Daily report generation failed")
        if now.weekday() == 0 and now.hour == 0 and now.minute >= 5:
            try:
                send_weekly_report(now)
            except Exception:
                app.logger.exception("Weekly report generation failed")
        if now.day == 1 and now.hour == 0 and now.minute >= 10:
            try:
                send_monthly_report(now)
            except Exception:
                app.logger.exception("Monthly report generation failed")
        time.sleep(20)



@app.get("/bridge/status")
@bridge_auth
def bridge_status():
    with db() as con:
        rows = con.execute("SELECT status,COUNT(*) AS n FROM commands GROUP BY status").fetchall()
    return jsonify(ok=True, counts={r["status"]:r["n"] for r in rows})


init_db()
register_webhook()
threading.Thread(target=daily_report_loop, name="azzam-daily-report", daemon=True).start()
