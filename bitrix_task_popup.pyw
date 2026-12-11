# -*- coding: utf-8 -*-
"""
Всплывающее окно поверх всех окон при получении новой задачи в Битрикс24.

Работает через входящий вебхук Битрикс24 (облако), опрашивает задачи
каждые N секунд. Только стандартная библиотека Python — ничего ставить не нужно.

Запуск:      двойной клик по bitrix_task_popup.pyw
Проверка:    pythonw bitrix_task_popup.pyw --test   (показать пример окна)
Остановка:   pythonw bitrix_task_popup.pyw --stop   (или stop.bat)
"""
import configparser
import json
import logging
import os
import queue
import re
import socket
import sys
import threading
import time
import urllib.error
import urllib.request
import webbrowser
from datetime import datetime

import tkinter as tk

APP_DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(APP_DIR, "config.ini")
STATE_PATH = os.path.join(APP_DIR, "state.json")
LOG_PATH = os.path.join(APP_DIR, "popup.log")
CONTROL_PORT = 48731  # локальный порт: защита от двойного запуска + команда --stop

logging.basicConfig(
    filename=LOG_PATH,
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
    encoding="utf-8",
)
log = logging.getLogger("popup")

# ----------------------------------------------------------------- настройки

DEFAULT_CONFIG = """[bitrix]
; Входящий вебхук: Битрикс24 -> Приложения -> Разработчикам -> Другое -> Входящий вебхук
; Права: Задачи (task). Скопируйте ссылку целиком, вида:
; https://exterior.bitrix24.ru/rest/15/abcd1234efgh5678/
webhook =

; ID сотрудника, чьи задачи отслеживаем. Пусто = владелец вебхука (число в ссылке после /rest/)
user_id =

; Показывать задачи, где я соисполнитель (yes/no)
also_accomplice = no

; Не показывать задачи, которые я поставил сам себе (yes/no)
skip_own = yes

; Показывать окно только если в названии задачи есть этот текст (пусто = все задачи)
; Например: веб-форма
title_filter =

[popup]
; Как часто проверять новые задачи, секунд (не меньше 10)
interval = 30
; Звуковой сигнал (yes/no)
sound = yes
; Повторять сигнал каждые N секунд, пока окно не закрыто (0 = не повторять)
repeat_sound = 60
; Сколько окон показывать одновременно (остальные — одним окном-сводкой)
max_windows = 5
"""


def load_config():
    if not os.path.exists(CONFIG_PATH):
        with open(CONFIG_PATH, "w", encoding="utf-8") as f:
            f.write(DEFAULT_CONFIG)
    cp = configparser.ConfigParser()
    cp.read_string(DEFAULT_CONFIG)
    cp.read(CONFIG_PATH, encoding="utf-8")
    b, p = cp["bitrix"], cp["popup"]
    webhook = b.get("webhook", "").strip()
    if webhook and not webhook.endswith("/"):
        webhook += "/"
    user_id = b.get("user_id", "").strip()
    if not user_id:
        m = re.search(r"/rest/(\d+)/", webhook)
        user_id = m.group(1) if m else ""
    m = re.match(r"(https?://[^/]+)", webhook)
    return {
        "webhook": webhook,
        "portal": m.group(1) if m else "",
        "user_id": user_id,
        "also_accomplice": b.getboolean("also_accomplice", False),
        "skip_own": b.getboolean("skip_own", True),
        "title_filter": b.get("title_filter", "").strip().lower(),
        "interval": max(10, p.getint("interval", 30)),
        "sound": p.getboolean("sound", True),
        "repeat_sound": max(0, p.getint("repeat_sound", 60)),
        "max_windows": max(1, p.getint("max_windows", 5)),
    }


def load_state():
    try:
        with open(STATE_PATH, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


def save_state(state):
    try:
        with open(STATE_PATH, "w", encoding="utf-8") as f:
            json.dump(state, f)
    except Exception as e:
        log.warning("Не удалось сохранить state.json: %s", e)


# ----------------------------------------------------------------- Битрикс24 API


class Bitrix:
    def __init__(self, cfg):
        self.cfg = cfg

    def call(self, method, params=None):
        url = self.cfg["webhook"] + method + ".json"
        data = json.dumps(params or {}).encode("utf-8")
        req = urllib.request.Request(
            url, data=data, headers={"Content-Type": "application/json"}
        )
        try:
            with urllib.request.urlopen(req, timeout=25) as r:
                res = json.loads(r.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", "ignore")
            try:
                j = json.loads(body)
                raise RuntimeError(
                    "%s: %s" % (j.get("error"), j.get("error_description", ""))
                )
            except ValueError:
                raise RuntimeError("HTTP %s: %s" % (e.code, body[:200]))
        if isinstance(res, dict) and "error" in res:
            raise RuntimeError(
                "%s: %s" % (res["error"], res.get("error_description", ""))
            )
        return res.get("result")

    SELECT = ["ID", "TITLE", "DESCRIPTION", "CREATED_BY", "RESPONSIBLE_ID",
              "DEADLINE", "PRIORITY", "CREATED_DATE", "GROUP_ID", "STATUS"]

    def _list(self, role_field, extra_filter, order):
        uid = self.cfg["user_id"]
        flt = {role_field: uid}
        flt.update(extra_filter)
        if self.cfg["skip_own"]:
            flt["!CREATED_BY"] = uid
        res = self.call("tasks.task.list", {
            "filter": flt, "order": order, "select": self.SELECT,
        }) or {}
        return res.get("tasks", []) if isinstance(res, dict) else []

    def _roles(self):
        roles = ["RESPONSIBLE_ID"]
        if self.cfg["also_accomplice"]:
            roles.append("ACCOMPLICE")
        return roles

    def max_task_id(self):
        best = 0
        for role in self._roles():
            for t in self._list(role, {}, {"ID": "desc"})[:1]:
                best = max(best, int(tget(t, "id") or 0))
        return best

    def new_tasks(self, last_id):
        found = {}
        for role in self._roles():
            for t in self._list(role, {">ID": last_id}, {"ID": "asc"}):
                tid = int(tget(t, "id") or 0)
                if tid > last_id:
                    found[tid] = t
        return [found[k] for k in sorted(found)]

    def start_task(self, task_id):
        return self.call("tasks.task.start", {"taskId": task_id})

    def task_url(self, task_id):
        return "%s/company/personal/user/%s/tasks/task/view/%s/" % (
            self.cfg["portal"], self.cfg["user_id"], task_id)


def tget(t, key):
    """Битрикс отдаёт ключи то в camelCase, то в ВЕРХНЕМ_РЕГИСТРЕ."""
    if key in t:
        return t[key]
    up = re.sub(r"([a-z])([A-Z])", r"\1_\2", key).upper()
    return t.get(up)


def clean_text(s, limit=450):
    s = s or ""
    s = re.sub(r"\[/?[^\]]{1,40}\]", "", s)      # BB-коды [b], [url=...] и т.п.
    s = re.sub(r"<[^>]+>", "", s)                 # HTML-теги
    s = re.sub(r"\n{3,}", "\n\n", s).strip()
    return s if len(s) <= limit else s[:limit].rstrip() + "…"


def fmt_date(s):
    if not s:
        return "не указан"
    try:
        d = datetime.fromisoformat(str(s))
        return d.strftime("%d.%m.%Y %H:%M")
    except ValueError:
        return str(s)


# ----------------------------------------------------------------- окно задачи

C_HEAD = "#2fc6f6"      # фирменный голубой Битрикс24
C_HEAD_HIGH = "#e5484d"  # важная задача
C_BG = "#ffffff"
C_TEXT = "#1f2a37"
C_MUTED = "#6b7785"
C_BTN = "#3bc8f5"
C_BTN_GREEN = "#9dcf00"


class TaskPopup:
    WIDTH = 440

    def __init__(self, app, task, slot):
        self.app = app
        self.task = task
        self.closed = False
        self.task_id = int(tget(task, "id") or 0)
        high = str(tget(task, "priority")) == "2"

        w = self.win = tk.Toplevel(app.root)
        w.title("Новая задача в Битрикс24")
        w.configure(bg=C_BG)
        w.resizable(False, False)
        w.attributes("-topmost", True)
        w.protocol("WM_DELETE_WINDOW", self.close)

        head = tk.Frame(w, bg=C_HEAD_HIGH if high else C_HEAD)
        head.pack(fill="x")
        tk.Label(head, text=("❗ ВАЖНАЯ ЗАДАЧА" if high else "Новая задача")
                 + "   #%s" % self.task_id,
                 bg=head["bg"], fg="white", font=("Segoe UI", 11, "bold"),
                 padx=14, pady=8, anchor="w").pack(side="left")
        tk.Label(head, text=datetime.now().strftime("%H:%M"), bg=head["bg"],
                 fg="white", font=("Segoe UI", 10), padx=14).pack(side="right")

        body = tk.Frame(w, bg=C_BG, padx=16, pady=12)
        body.pack(fill="both")

        tk.Label(body, text=tget(task, "title") or "(без названия)", bg=C_BG,
                 fg=C_TEXT, font=("Segoe UI", 13, "bold"), justify="left",
                 wraplength=self.WIDTH - 32, anchor="w").pack(fill="x")

        creator = tget(task, "creator") or {}
        rows = [
            ("Поставил", creator.get("name") if isinstance(creator, dict) else None),
            ("Крайний срок", fmt_date(tget(task, "deadline"))),
            ("Создана", fmt_date(tget(task, "createdDate"))),
        ]
        grid = tk.Frame(body, bg=C_BG)
        grid.pack(fill="x", pady=(8, 4))
        for i, (k, v) in enumerate(rows):
            if not v:
                continue
            tk.Label(grid, text=k + ":", bg=C_BG, fg=C_MUTED,
                     font=("Segoe UI", 9)).grid(row=i, column=0, sticky="w")
            tk.Label(grid, text=v, bg=C_BG, fg=C_TEXT,
                     font=("Segoe UI", 9, "bold" if k == "Крайний срок" else "normal")
                     ).grid(row=i, column=1, sticky="w", padx=(8, 0))

        desc = clean_text(tget(task, "description"))
        if desc:
            box = tk.Frame(body, bg="#f3f6f9", padx=10, pady=8)
            box.pack(fill="x", pady=(6, 0))
            tk.Label(box, text=desc, bg="#f3f6f9", fg=C_TEXT, font=("Segoe UI", 9),
                     justify="left", wraplength=self.WIDTH - 52, anchor="w"
                     ).pack(fill="x")

        self.status = tk.Label(body, text="", bg=C_BG, fg=C_MUTED,
                               font=("Segoe UI", 8), anchor="w")
        self.status.pack(fill="x", pady=(6, 0))

        btns = tk.Frame(w, bg=C_BG, padx=16, pady=(0))
        btns.pack(fill="x", pady=(0, 14))
        self.btn_open = self._button(btns, "Открыть в Битрикс24", C_BTN, self.open)
        self.btn_start = self._button(btns, "Начать выполнение", C_BTN_GREEN, self.start)
        self._button(btns, "Закрыть", "#e6eaee", self.close, fg=C_TEXT)

        self.place(slot)
        w.after(50, self.grab_attention)
        self.keep_on_top()

    def _button(self, parent, text, color, cmd, fg="white"):
        b = tk.Button(parent, text=text, command=cmd, bg=color, fg=fg,
                      activebackground=color, activeforeground=fg, relief="flat",
                      font=("Segoe UI", 9, "bold"), padx=10, pady=5, cursor="hand2",
                      bd=0)
        b.pack(side="left", padx=(0, 6))
        return b

    def place(self, slot):
        w = self.win
        w.update_idletasks()
        sw, sh = w.winfo_screenwidth(), w.winfo_screenheight()
        ww, wh = self.WIDTH, w.winfo_reqheight()
        x = sw - ww - 20 - slot * 28
        y = max(10, sh - wh - 90 - slot * 40)
        w.geometry("%dx%d+%d+%d" % (ww, wh, x, y))

    def grab_attention(self):
        w = self.win
        w.deiconify()
        w.lift()
        w.attributes("-topmost", True)
        try:
            w.focus_force()
        except tk.TclError:
            pass
        flash_window(w)
        if self.app.cfg["sound"]:
            beep()

    def keep_on_top(self):
        """Другие программы тоже умеют вставать сверху — раз в 2 сек. возвращаемся."""
        if self.closed:
            return
        try:
            self.win.attributes("-topmost", True)
            self.win.lift()
        except tk.TclError:
            return
        self.win.after(2000, self.keep_on_top)

    def open(self):
        webbrowser.open(self.app.api.task_url(self.task_id))

    def start(self):
        self.btn_start.config(state="disabled", text="Запускаю…")
        self.app.run_async(lambda: self.app.api.start_task(self.task_id),
                           self._started)

    def _started(self, ok, result):
        if self.closed:
            return
        if ok:
            self.btn_start.config(text="✓ В работе", bg="#e6eaee", fg=C_TEXT)
            self.status.config(text="Задача переведена в статус «Выполняется».")
        else:
            self.btn_start.config(state="normal", text="Начать выполнение")
            self.status.config(text="Ошибка: %s" % result, fg="#c0392b")

    def close(self):
        self.closed = True
        try:
            self.win.destroy()
        except tk.TclError:
            pass
        self.app.popup_closed(self)


class SummaryPopup(TaskPopup):
    """Если новых задач больше max_windows — одна сводка вместо пачки окон."""

    def __init__(self, app, count, slot):
        fake = {"id": 0, "title": "Ещё %d новых задач(и)" % count,
                "description": "Откройте список задач в Битрикс24, чтобы посмотреть все."}
        super().__init__(app, fake, slot)
        self.btn_start.pack_forget()

    def open(self):
        webbrowser.open("%s/company/personal/user/%s/tasks/" % (
            self.app.cfg["portal"], self.app.cfg["user_id"]))


# ----------------------------------------------------------------- Windows-мелочи


def beep():
    try:
        import winsound
        winsound.MessageBeep(winsound.MB_ICONEXCLAMATION)
    except Exception:
        pass


def flash_window(win):
    """Мигание кнопки на панели задач (Windows)."""
    try:
        import ctypes
        from ctypes import wintypes

        class FLASHWINFO(ctypes.Structure):
            _fields_ = [("cbSize", wintypes.UINT), ("hwnd", wintypes.HWND),
                        ("dwFlags", wintypes.DWORD), ("uCount", wintypes.UINT),
                        ("dwTimeout", wintypes.DWORD)]

        hwnd = ctypes.windll.user32.GetParent(win.winfo_id())
        info = FLASHWINFO(ctypes.sizeof(FLASHWINFO), hwnd, 3 | 12, 0, 0)  # ALL|TIMERNOFG
        ctypes.windll.user32.FlashWindowEx(ctypes.byref(info))
    except Exception:
        pass


def set_dpi_aware():
    try:
        import ctypes
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        pass


# ----------------------------------------------------------------- приложение


class App:
    def __init__(self, cfg, test=False):
        self.cfg = cfg
        self.api = Bitrix(cfg)
        self.q = queue.Queue()
        self.popups = []
        self.stop_event = threading.Event()

        self.root = tk.Tk()
        self.root.withdraw()
        self.root.after(300, self.pump)
        if cfg["repeat_sound"] and cfg["sound"]:
            self.root.after(cfg["repeat_sound"] * 1000, self.repeat_sound)

        if test:
            self.show_tasks(sample_tasks())
        else:
            self.toast("Мониторинг задач Битрикс24 запущен",
                       "Проверка каждые %d сек." % cfg["interval"])
            threading.Thread(target=self.poll_loop, daemon=True).start()
            threading.Thread(target=self.control_listener, daemon=True).start()

    # --- фоновые потоки
    def poll_loop(self):
        state = load_state()
        last_id = int(state.get("last_id") or 0)
        first = True
        errors_shown = False
        while not self.stop_event.is_set():
            try:
                if last_id == 0:
                    last_id = self.api.max_task_id()
                    log.info("Первый запуск, последняя задача #%s", last_id)
                    save_state({"last_id": last_id})
                else:
                    tasks = self.api.new_tasks(last_id)
                    if tasks:
                        last_id = max(int(tget(t, "id")) for t in tasks)
                        save_state({"last_id": last_id})
                        flt = self.cfg["title_filter"]
                        if flt:
                            tasks = [t for t in tasks
                                     if flt in (tget(t, "title") or "").lower()]
                        if tasks:
                            log.info("Новые задачи: %s",
                                     [tget(t, "id") for t in tasks])
                            self.q.put(("tasks", tasks))
                errors_shown = False
            except Exception as e:
                log.error("Ошибка опроса: %s", e)
                if first or not errors_shown:
                    self.q.put(("error", str(e)))
                    errors_shown = True
            first = False
            self.stop_event.wait(self.cfg["interval"])

    def control_listener(self):
        srv = self.server
        while True:
            try:
                conn, _ = srv.accept()
                data = conn.recv(64)
                conn.close()
                if data.strip() == b"stop":
                    self.q.put(("stop", None))
                    return
            except Exception:
                return

    def run_async(self, fn, callback):
        def work():
            try:
                self.q.put(("cb", (callback, True, fn())))
            except Exception as e:
                self.q.put(("cb", (callback, False, str(e))))
        threading.Thread(target=work, daemon=True).start()

    # --- главный поток (Tk)
    def pump(self):
        try:
            while True:
                kind, payload = self.q.get_nowait()
                if kind == "tasks":
                    self.show_tasks(payload)
                elif kind == "error":
                    self.toast("Битрикс24: ошибка подключения", payload[:300],
                               error=True)
                elif kind == "cb":
                    cb, ok, res = payload
                    cb(ok, res)
                elif kind == "stop":
                    self.quit()
                    return
        except queue.Empty:
            pass
        self.root.after(300, self.pump)

    def show_tasks(self, tasks):
        free = self.cfg["max_windows"] - len(self.popups)
        shown, rest = tasks[:max(free, 0)], tasks[max(free, 0):]
        for t in shown:
            self.popups.append(TaskPopup(self, t, len(self.popups)))
        if rest:
            self.popups.append(SummaryPopup(self, len(rest), len(self.popups)))

    def popup_closed(self, p):
        if p in self.popups:
            self.popups.remove(p)
        if getattr(self, "test_mode", False) and not self.popups:
            self.quit()

    def repeat_sound(self):
        if any(not p.closed for p in self.popups):
            beep()
            for p in self.popups:
                flash_window(p.win)
        self.root.after(self.cfg["repeat_sound"] * 1000, self.repeat_sound)

    def toast(self, title, text, error=False, ms=6000):
        w = tk.Toplevel(self.root)
        w.overrideredirect(True)
        w.attributes("-topmost", True)
        color = "#c0392b" if error else C_HEAD
        f = tk.Frame(w, bg=color, padx=2, pady=2)
        f.pack()
        inner = tk.Frame(f, bg=C_BG, padx=14, pady=10)
        inner.pack()
        tk.Label(inner, text=title, bg=C_BG, fg=color,
                 font=("Segoe UI", 10, "bold"), anchor="w").pack(fill="x")
        tk.Label(inner, text=text, bg=C_BG, fg=C_TEXT, font=("Segoe UI", 9),
                 wraplength=340, justify="left", anchor="w").pack(fill="x")
        w.update_idletasks()
        x = w.winfo_screenwidth() - w.winfo_reqwidth() - 20
        y = w.winfo_screenheight() - w.winfo_reqheight() - 90
        w.geometry("+%d+%d" % (x, y))
        w.bind("<Button-1>", lambda e: w.destroy())
        w.after(ms if not error else ms * 3, w.destroy)

    def quit(self):
        self.stop_event.set()
        try:
            self.root.destroy()
        except tk.TclError:
            pass

    def run(self):
        self.root.mainloop()


def sample_tasks():
    return [{
        "id": 12345,
        "title": "Подготовить счёт и проверить остатки по заказу клиента «Пример»",
        "description": "[b]Клиент[/b]: ООО Пример\nНужно до конца дня выставить счёт "
                       "на камеры Dahua и комплект Ajax, проверить наличие на складе.",
        "creator": {"name": "Иван Петров"},
        "deadline": datetime.now().replace(hour=18, minute=0).isoformat(),
        "createdDate": datetime.now().isoformat(),
        "priority": "2",
    }]


def error_box(text):
    root = tk.Tk()
    root.withdraw()
    from tkinter import messagebox
    root.attributes("-topmost", True)
    messagebox.showerror("Битрикс24 — всплывающие задачи", text, parent=root)
    root.destroy()


def main():
    set_dpi_aware()
    args = [a.lower() for a in sys.argv[1:]]

    if "--stop" in args:
        try:
            with socket.create_connection(("127.0.0.1", CONTROL_PORT), timeout=3) as s:
                s.sendall(b"stop")
        except OSError:
            pass
        return

    cfg = load_config()

    if "--test" in args:
        cfg.setdefault("portal", "https://example.bitrix24.ru")
        app = App(cfg, test=True)
        app.test_mode = True
        app.run()
        return

    if not cfg["webhook"] or not cfg["user_id"]:
        error_box("Не указан вебхук Битрикс24.\n\nОткройте файл config.ini рядом с "
                  "программой и вставьте ссылку входящего вебхука в строку webhook =")
        try:
            os.startfile(CONFIG_PATH)
        except Exception:
            pass
        return

    # защита от двойного запуска
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        server.bind(("127.0.0.1", CONTROL_PORT))
        server.listen(1)
    except OSError:
        error_box("Программа уже запущена.\n\nЧтобы остановить её, запустите stop.bat.")
        return

    log.info("Старт. Пользователь %s, портал %s", cfg["user_id"], cfg["portal"])
    app = App.__new__(App)
    app.server = server
    App.__init__(app, cfg)
    app.run()
    log.info("Остановлено")


if __name__ == "__main__":
    main()
