// vfm-discord-bridge.exe: Discord's IPC pipe in the game's Wine prefix.
//
// Discord's SDKs on Windows connect to \\.\pipe\discord-ipc-N. In VRChat for Mac the
// Discord app runs on the Mac, so this process serves discord-ipc-0 and copies each
// connection to the guest relay on 127.0.0.1:4120 (vfm-discord.c), which forwards it to
// vfm-vmm (vmm/src/discord.rs). vfm-proton starts it in the game's Wine session.
//
// It registers as a Wine system process, as Proton's steam.exe does (Proton
// steam_helper/steam.c), so it never keeps the session open: Wine signals the returned
// event when the game and Proton's steam.exe have exited, and the bridge exits.
//
// SPDX-License-Identifier: MIT
#include <winsock2.h>
#include <windows.h>
#include <winternl.h>

#define RELAY_PORT 4120
#define MAX_CLIENTS 8
#define BUFFER_SIZE 65536
// Wine's NtSetInformationProcess class (Wine include/winternl.h).
#define PROCESS_WINE_MAKE_PROCESS_SYSTEM 1000

typedef NTSTATUS(NTAPI *SetInformationProcess)(HANDLE, ULONG, void *, ULONG);

static volatile LONG clients;

struct connection {
    HANDLE pipe;
    SOCKET relay;
};

// The pipe is overlapped so that connections can be awaited alongside the shutdown
// event; each transfer waits for its own completion.
static BOOL pipe_io(HANDLE pipe, BOOL write, char *data, DWORD size, DWORD *done) {
    OVERLAPPED overlapped = {0};
    if (!(overlapped.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL))) return FALSE;
    BOOL ok = write ? WriteFile(pipe, data, size, NULL, &overlapped) : ReadFile(pipe, data, size, NULL, &overlapped);
    if (ok || GetLastError() == ERROR_IO_PENDING) ok = GetOverlappedResult(pipe, &overlapped, done, TRUE);
    CloseHandle(overlapped.hEvent);
    return ok;
}

static SOCKET connect_relay(void) {
    SOCKET relay = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (relay == INVALID_SOCKET) return relay;
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons(RELAY_PORT);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL on = TRUE;
    setsockopt(relay, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
    if (connect(relay, (struct sockaddr *)&address, sizeof address) != 0) {
        closesocket(relay);
        return INVALID_SOCKET;
    }
    return relay;
}

static DWORD WINAPI relay_to_pipe(void *argument) {
    struct connection *connection = argument;
    char *data = HeapAlloc(GetProcessHeap(), 0, BUFFER_SIZE);
    int received;
    while (data && (received = recv(connection->relay, data, BUFFER_SIZE, 0)) > 0) {
        DWORD offset = 0, written;
        while (offset < (DWORD)received &&
               pipe_io(connection->pipe, TRUE, data + offset, (DWORD)received - offset, &written) && written)
            offset += written;
        if (offset < (DWORD)received) break;
    }
    HeapFree(GetProcessHeap(), 0, data);
    // Ends the pending pipe read in serve().
    DisconnectNamedPipe(connection->pipe);
    return 0;
}

static DWORD WINAPI serve(void *argument) {
    struct connection connection = {argument, connect_relay()};
    char *data = HeapAlloc(GetProcessHeap(), 0, BUFFER_SIZE);
    HANDLE thread = NULL;
    if (data && connection.relay != INVALID_SOCKET &&
        (thread = CreateThread(NULL, 0, relay_to_pipe, &connection, 0, NULL))) {
        DWORD size;
        while (pipe_io(connection.pipe, FALSE, data, BUFFER_SIZE, &size)) {
            DWORD offset = 0;
            int sent = 0;
            while (offset < size && (sent = send(connection.relay, data + offset, (int)(size - offset), 0)) > 0)
                offset += (DWORD)sent;
            if (offset < size) break;
        }
        // Ends the pending receive in relay_to_pipe().
        shutdown(connection.relay, SD_BOTH);
        WaitForSingleObject(thread, INFINITE);
        CloseHandle(thread);
    }
    if (connection.relay != INVALID_SOCKET) closesocket(connection.relay);
    HeapFree(GetProcessHeap(), 0, data);
    DisconnectNamedPipe(connection.pipe);
    CloseHandle(connection.pipe);
    InterlockedDecrement(&clients);
    return 0;
}

int WINAPI WinMain(HINSTANCE instance, HINSTANCE previous, LPSTR command_line, int show) {
    (void)instance, (void)previous, (void)command_line, (void)show;
    HANDLE shutdown_event = NULL;
    SetInformationProcess set_information =
        (SetInformationProcess)(void *)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtSetInformationProcess");
    // Outside Wine, or without the system-process event, the bridge would hold the
    // session open after the game exits.
    if (!set_information ||
        set_information(GetCurrentProcess(), PROCESS_WINE_MAKE_PROCESS_SYSTEM, &shutdown_event, sizeof(HANDLE *)) != 0 ||
        !shutdown_event)
        return 1;
    WSADATA winsock;
    if (WSAStartup(MAKEWORD(2, 2), &winsock) != 0) return 1;
    HANDLE connected = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!connected) return 1;
    DWORD first = FILE_FLAG_FIRST_PIPE_INSTANCE;
    for (;;) {
        HANDLE pipe = CreateNamedPipeW(L"\\\\.\\pipe\\discord-ipc-0", PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | first,
                                       PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                                       PIPE_UNLIMITED_INSTANCES, BUFFER_SIZE, BUFFER_SIZE, 0, NULL);
        // The first instance fails when another bridge already serves this session.
        if (pipe == INVALID_HANDLE_VALUE) return first ? 0 : 1;
        first = 0;
        OVERLAPPED overlapped = {0};
        overlapped.hEvent = connected;
        ResetEvent(connected);
        DWORD error = ConnectNamedPipe(pipe, &overlapped) ? ERROR_PIPE_CONNECTED : GetLastError();
        if (error == ERROR_IO_PENDING) {
            HANDLE events[2] = {shutdown_event, connected};
            if (WaitForMultipleObjects(2, events, FALSE, INFINITE) != WAIT_OBJECT_0 + 1) break;
            DWORD unused;
            error = GetOverlappedResult(pipe, &overlapped, &unused, FALSE) ? ERROR_PIPE_CONNECTED : GetLastError();
        }
        HANDLE thread = NULL;
        if (error == ERROR_PIPE_CONNECTED && InterlockedIncrement(&clients) <= MAX_CLIENTS &&
            (thread = CreateThread(NULL, 0, serve, pipe, 0, NULL))) {
            CloseHandle(thread);
            continue;
        }
        if (error == ERROR_PIPE_CONNECTED) InterlockedDecrement(&clients);
        DisconnectNamedPipe(pipe);
        CloseHandle(pipe);
    }
    // The session is ending. Returning ends the process and its connections.
    return 0;
}
