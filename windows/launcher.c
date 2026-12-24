// ZigveeApp.exe: what the Start menu, desktop and taskbar shortcuts run.
//
// It starts "zigvee.exe --gui" without a console window, brings the open window forward when Zigvee is
// already running, and gives the window its own taskbar identity (otherwise Windows files it under Edge).
#define UNICODE
#define _UNICODE
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <initguid.h>
#include <shellapi.h>
#include <shobjidl.h>
#include <propkey.h>
#include <propsys.h>
#include <tlhelp32.h>
#include <wchar.h>

#define APP_ID L"Zigvee.Desktop"                 // same value as AppUserModelID in installer.iss
#define APP_MUTEX L"Local\\ZigveeDesktopApp"     // held by zigvee.exe --gui (DesktopLauncher.run)

static WCHAR selfPath[MAX_PATH];

typedef struct { DWORD backend; DWORD browsers[64]; int count; } Family;   // backend 0 = any zigvee.exe
typedef struct { Family family; HWND first; BOOL tag; } Search;

// Browser processes started directly by zigvee.exe. Their windows are the Zigvee windows.
static void findFamily(Family *f) {
    f->count = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return;
    PROCESSENTRY32W e = { sizeof e };
    DWORD parents[64]; int parentCount = 0;
    if (f->backend) parents[parentCount++] = f->backend;
    else for (BOOL ok = Process32FirstW(snap, &e); ok && parentCount < 64; ok = Process32NextW(snap, &e))
        if (!_wcsicmp(e.szExeFile, L"zigvee.exe")) parents[parentCount++] = e.th32ProcessID;
    e.dwSize = sizeof e;
    for (BOOL ok = Process32FirstW(snap, &e); ok && f->count < 64; ok = Process32NextW(snap, &e)) {
        if (_wcsicmp(e.szExeFile, L"msedge.exe") && _wcsicmp(e.szExeFile, L"chrome.exe")) continue;
        for (int i = 0; i < parentCount; i++)
            if (e.th32ParentProcessID == parents[i]) { f->browsers[f->count++] = e.th32ProcessID; break; }
    }
    CloseHandle(snap);
}

static void setText(IPropertyStore *store, const PROPERTYKEY *key, const WCHAR *text) {
    PROPVARIANT v; PropVariantInit(&v);
    v.vt = VT_LPWSTR; v.pwszVal = (LPWSTR)text;
    store->lpVtbl->SetValue(store, key, &v);
}

static void tagWindow(HWND window) {
    IPropertyStore *store = NULL;
    if (FAILED(SHGetPropertyStoreForWindow(window, &IID_IPropertyStore, (void **)&store))) return;
    PROPVARIANT now; PropVariantInit(&now);
    store->lpVtbl->GetValue(store, &PKEY_AppUserModel_ID, &now);
    if (now.vt != VT_LPWSTR || wcscmp(now.pwszVal, APP_ID)) {
        WCHAR quoted[MAX_PATH + 3], icon[MAX_PATH + 3];
        swprintf_s(quoted, MAX_PATH + 3, L"\"%s\"", selfPath);
        swprintf_s(icon, MAX_PATH + 3, L"%s,0", selfPath);
        setText(store, &PKEY_AppUserModel_RelaunchCommand, quoted);   // what a pinned button runs
        setText(store, &PKEY_AppUserModel_RelaunchDisplayNameResource, L"Zigvee");
        setText(store, &PKEY_AppUserModel_RelaunchIconResource, icon);
        setText(store, &PKEY_AppUserModel_ID, APP_ID);
        store->lpVtbl->Commit(store);
    }
    PropVariantClear(&now);
    store->lpVtbl->Release(store);
}

static BOOL CALLBACK eachWindow(HWND window, LPARAM param) {
    Search *s = (Search *)param;
    WCHAR name[64]; DWORD pid = 0;
    if (!IsWindowVisible(window) || GetWindow(window, GW_OWNER)) return TRUE;
    if (!GetClassNameW(window, name, 64) || wcsncmp(name, L"Chrome_WidgetWin_", 17)) return TRUE;
    GetWindowThreadProcessId(window, &pid);
    for (int i = 0; i < s->family.count; i++) if (s->family.browsers[i] == pid) {
        if (!s->first) s->first = window;
        if (s->tag) tagWindow(window);
        break;
    }
    return TRUE;
}

static HWND findWindows(DWORD backend, BOOL tag, int *browsers) {
    Search s = {0};
    s.family.backend = backend; s.tag = tag;
    findFamily(&s.family);
    if (browsers) *browsers = s.family.count;
    if (s.family.count) EnumWindows(eachWindow, (LPARAM)&s);
    return s.first;
}

static BOOL isRunning(void) {
    HANDLE m = OpenMutexW(SYNCHRONIZE, FALSE, APP_MUTEX);
    if (m) CloseHandle(m);
    return m != NULL;
}

static int fail(const WCHAR *text) {
    MessageBoxW(NULL, text, L"Zigvee", MB_OK | MB_ICONERROR | MB_SETFOREGROUND);
    return 1;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR args, int show) {
    (void)instance; (void)previous; (void)args; (void)show;
    if (!GetModuleFileNameW(NULL, selfPath, MAX_PATH) || GetLastError() == ERROR_INSUFFICIENT_BUFFER)
        return fail(L"Zigvee is installed in a folder whose path is too long.");
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);

    // Two quick clicks: the second launcher waits here until the first has started the app.
    HANDLE starting = CreateMutexW(NULL, FALSE, L"Local\\ZigveeLauncherStarting");
    if (starting) WaitForSingleObject(starting, 15000);

    // Already open: show that window. If it is just closing, wait for it to finish and start again.
    for (int i = 0; i < 60 && isRunning(); i++) {
        HWND open = findWindows(0, FALSE, NULL);
        if (open) {
            if (IsIconic(open)) ShowWindow(open, SW_RESTORE);
            SetForegroundWindow(open);
            return 0;
        }
        Sleep(250);
    }
    if (isRunning()) return fail(L"Zigvee is already running, but its window could not be found.\n\nEnd zigvee.exe in Task Manager, then open Zigvee again.");

    WCHAR folder[MAX_PATH], exe[MAX_PATH + 16], command[MAX_PATH + 32], home[MAX_PATH];
    wcscpy_s(folder, MAX_PATH, selfPath);
    *wcsrchr(folder, L'\\') = 0;
    swprintf_s(exe, MAX_PATH + 16, L"%s\\zigvee.exe", folder);
    swprintf_s(command, MAX_PATH + 32, L"\"%s\" --gui", exe);
    // Start in the user's folder so the install folder is never locked by a tool Zigvee runs.
    DWORD n = GetEnvironmentVariableW(L"USERPROFILE", home, MAX_PATH);
    STARTUPINFOW si = { sizeof si };
    PROCESS_INFORMATION pi;
    if (!CreateProcessW(exe, command, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, n && n < MAX_PATH ? home : NULL, &si, &pi))
        return fail(L"zigvee.exe could not be started. Install Zigvee again.");
    CloseHandle(pi.hThread);

    // Stay until the app closes, tagging each new window (Ctrl+Shift+N opens more).
    BOOL seen = FALSE, asked = FALSE;
    ULONGLONG began = GetTickCount64();
    while (WaitForSingleObject(pi.hProcess, seen ? 1000 : 100) == WAIT_TIMEOUT) {
        int browsers = 0;
        if (findWindows(pi.dwProcessId, TRUE, &browsers) && !seen) {
            seen = TRUE;
            if (starting) ReleaseMutex(starting);
        }
        // No Edge or Chrome: Zigvee opened in the default browser and there is no window to close.
        if (!seen && !asked && !browsers && GetTickCount64() - began > 30000) {
            asked = TRUE;
            if (starting) ReleaseMutex(starting);
            MessageBoxW(NULL, L"Zigvee is open in your web browser.\n\nLeave this message open while you use it. Click OK to quit Zigvee.", L"Zigvee", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
            TerminateProcess(pi.hProcess, 0);
        }
    }
    DWORD code = 0;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    if (!seen && !asked && code) return fail(L"Zigvee could not start.\n\nTo see why, open a terminal in the Zigvee folder and run:  zigvee.exe --gui");
    return 0;
}
