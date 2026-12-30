// Задачи Битрикс24 — запуск popup.ps1 без чёрного окна.  © 2026 Andrei Chiru
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <wchar.h>

static const wchar_t *TITLE = L"Задачи Битрикс24";

int WINAPI WinMain(HINSTANCE hInst, HINSTANCE hPrev, LPSTR lpCmd, int nShow) {
    wchar_t dir[MAX_PATH * 2], script[MAX_PATH * 2], ps[MAX_PATH], line[8192];

    DWORD n = GetModuleFileNameW(NULL, dir, MAX_PATH * 2);
    if (n == 0 || n >= MAX_PATH * 2) return 1;
    wchar_t *slash = wcsrchr(dir, L'\\');
    if (slash) *slash = 0;

    _snwprintf(script, MAX_PATH * 2, L"%ls\\popup.ps1", dir);
    script[MAX_PATH * 2 - 1] = 0;
    if (GetFileAttributesW(script) == INVALID_FILE_ATTRIBUTES) {
        MessageBoxW(NULL, L"Рядом с программой не найден файл popup.ps1.\n\n"
                          L"Файлы Bitrix24Tasks.exe, popup.ps1 и config.ini должны лежать в одной папке.",
                    TITLE, MB_ICONERROR);
        return 1;
    }

    UINT sl = GetSystemDirectoryW(ps, MAX_PATH);
    if (sl == 0 || sl > MAX_PATH - 40) return 1;
    wcscat(ps, L"\\WindowsPowerShell\\v1.0\\powershell.exe");

    // аргументы, переданные exe (например -Test), передаём скрипту
    const wchar_t *args = GetCommandLineW();
    if (*args == L'"') { args++; while (*args && *args != L'"') args++; if (*args) args++; }
    else { while (*args && *args != L' ' && *args != L'\t') args++; }
    while (*args == L' ' || *args == L'\t') args++;

    _snwprintf(line, 8192,
        L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"%ls\" %ls",
        ps, script, args);
    line[8191] = 0;

    STARTUPINFOW si; PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof si); ZeroMemory(&pi, sizeof pi);
    si.cb = sizeof si;
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    if (!CreateProcessW(NULL, line, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, dir, &si, &pi)) {
        wchar_t msg[512];
        _snwprintf(msg, 512, L"Не удалось запустить PowerShell (код ошибки %lu).", GetLastError());
        msg[511] = 0;
        MessageBoxW(NULL, msg, TITLE, MB_ICONERROR);
        return 1;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return 0;
}
