# Bitrix24 Task Popup

A small Windows tray program that watches your Bitrix24 tasks and shows them in pop-up windows on top of all other programs.
It runs on the PowerShell that comes with Windows 10/11, so you don't need to install Python or anything else.

*Русское описание — ниже.*

## Features

- **New task alerts**: every new task assigned to you opens its own pop-up window, with a sound and a blink. The window stays on top but does not take keyboard focus, so it can't catch your typing.
- **Open tasks list**: all your unfinished tasks in one window, grouped and coloured:
  - red: overdue;
  - green: new (last 24 h);
  - blue: in progress;
  - white: waiting.
- The list refreshes every 30 seconds: new tasks are added, and started or closed ones disappear.
- **One-click actions**: start a task (`tasks.task.start`) or open it in the browser, for one task or several at once.
- **Tray icon menu**: *Check now*, *Demo window*, *Settings*, *Log*, *Exit*.
- **Tolerant of network drops**: short outages are only logged, and a warning appears after about 1.5 minutes without a connection.
- **Settings** in a plain `config.ini`, applied without restarting the program.

## How it works

The program calls the Bitrix24 REST API through a personal **incoming webhook** (`tasks.task.list`, `tasks.task.start`) every 30 seconds.
The UI is Windows Forms, built from PowerShell.
`Bitrix24Tasks.exe` is a tiny native launcher (C, ~90 KB) that starts `popup.ps1` without a console window.

```
Bitrix24Tasks.exe  ->  powershell.exe -File popup.ps1  ->  Bitrix24 REST API (webhook)
                                   |
                         tray icon + pop-up windows
```

## Files

| File | Purpose |
| --- | --- |
| `popup.ps1` | the program |
| `config.example.ini` | settings template, copied to `config.ini` |
| `CreateShortcut.bat` | creates a desktop shortcut and, optionally, autostart |
| `launcher/` | source of `Bitrix24Tasks.exe` (C + icon + version info) |
| `bitrix_task_popup.pyw` | *(history only)* first version in Python |

## Installation

1. In Bitrix24, create an incoming webhook: **Applications → Developer resources → Other → Incoming webhook**. Give it the **Tasks (task)** permission only, then copy the URL.
2. Download `Bitrix24Tasks.zip` from [Releases](../../releases) and unpack it into a folder.
3. Copy `config.example.ini` to `config.ini` and paste the webhook URL after `webhook =`.
4. Run `CreateShortcut.bat`. It puts a **"Задачи Битрикс24"** shortcut on the desktop and asks whether to start the program with Windows.
5. Start the program with the shortcut. Its icon appears next to the clock.

## Building the launcher

The launcher is a cross-compiled standard Win32 GUI program, built with [Zig](https://ziglang.org/) on any OS:

```
pip install ziglang
cd launcher
python -m ziglang cc -target x86_64-windows-gnu -O2 -s -Wl,--subsystem,windows ^
    -o Bitrix24Tasks.exe launcher.c launcher.rc -luser32
```

## Security

The webhook URL works like a password. `config.ini` is listed in `.gitignore`, so never commit it and never share it.
If the URL leaks, delete the webhook in Bitrix24 and create a new one.

---

## Описание (RU)

Программа для Windows, которая показывает задачи Битрикс24 во всплывающих окнах поверх всех программ:

- окно на каждую новую задачу;
- список всех незакрытых задач, раскрашенный по группам: просроченные, новые, в работе, ждут выполнения;
- кнопки «Начать» и «Открыть».

Работает на встроенном в Windows PowerShell, устанавливать ничего не нужно. Запуск: `Bitrix24Tasks.exe`. Ярлык на рабочий стол и автозапуск создаёт `CreateShortcut.bat`. Настройки хранятся в `config.ini`, образец — `config.example.ini`.

© 2026 Andrei Chiru
