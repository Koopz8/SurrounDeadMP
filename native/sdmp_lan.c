/* sdmp_lan.dll - finds co-op games on the same network (F8 without an IP).
 *
 * UE4SS's Lua has no sockets, so this does the little networking the mod
 * needs. main.lua loads it with package.loadlib and calls the four functions
 * below. They take the lua_State but never touch it (UE4SS doesn't export the
 * Lua API) and return 0 results; everything is passed through small text files
 * next to the dll.
 *
 *   sdmp_host  call about once a second while hosting: answers searches on UDP
 *              7779 with the line in sdmp_lan_host.txt, stops 5 s after the
 *              last call
 *   sdmp_find  looks for hosts for 1.5 s (this PC, every local network, and
 *              the address in sdmp_lan_target.txt if any), then writes
 *              sdmp_lan_found.txt: "done", then one "ip<TAB>line" per host
 *   sdmp_ips   writes this PC's IPv4 addresses to sdmp_lan_ips.txt:
 *              "ip<TAB>has gateway 0/1<TAB>adapter"
 *   sdmp_clip  writes sdmp_lan_clip.txt: the clipboard if ALL of it is an IPv4
 *              address (with or without :port), otherwise nothing
 *
 * Nothing leaves the local network, except the search packet to an address the
 * player gave themselves. Build: native\build.bat
 */
#define _CRT_SECURE_NO_WARNINGS
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define PORT 7779
#define QUERY "SDMP?1"
#define REPLY "SDMP!1 "
#define QLEN 128            /* searches are padded, so an answer is never bigger */
#define MAXHOST 16
#define MAXIF 24
#define API __declspec(dllexport) int

static char g_dir[MAX_PATH];
static volatile LONG g_hosting, g_finding;
static volatile ULONGLONG g_alive;

BOOL WINAPI DllMain(HINSTANCE h, DWORD why, LPVOID r)
{
    (void)r;
    if (why == DLL_PROCESS_ATTACH) {
        char *s;
        DWORD n = GetModuleFileNameA(h, g_dir, MAX_PATH);
        if (n == 0 || n >= MAX_PATH) g_dir[0] = 0;
        s = strrchr(g_dir, '\\');
        if (s) s[1] = 0;
        DisableThreadLibraryCalls(h);
    }
    return TRUE;
}

static int path_of(char *out, size_t cap, const char *name)
{
    int n = _snprintf(out, cap, "%s%s", g_dir, name);
    return n > 0 && (size_t)n < cap;
}

/* whole file at once, so Lua never reads half of it */
static void put_file(const char *name, const char *txt)
{
    char p[MAX_PATH + 40], t[MAX_PATH + 48];
    FILE *f;
    if (!path_of(p, sizeof p, name)) return;
    _snprintf(t, sizeof t, "%s.tmp", p);
    t[sizeof t - 1] = 0;
    f = fopen(t, "wb");
    if (!f) return;
    fputs(txt, f);
    fclose(f);
    MoveFileExA(t, p, MOVEFILE_REPLACE_EXISTING);
}

/* first line, printable characters only */
static void get_line(const char *name, char *out, int cap)
{
    char p[MAX_PATH + 40];
    FILE *f;
    int i;
    out[0] = 0;
    if (!path_of(p, sizeof p, name)) return;
    f = fopen(p, "rb");
    if (!f) return;
    if (!fgets(out, cap, f)) out[0] = 0;
    fclose(f);
    for (i = 0; out[i]; i++) if (out[i] < 32 || out[i] > 126) { out[i] = 0; break; }
}

static DWORD WINAPI host_thread(LPVOID a)
{
    WSADATA w;
    SOCKET s = INVALID_SOCKET;
    unsigned id = GetCurrentProcessId() ^ GetTickCount();
    (void)a;
    if (WSAStartup(MAKEWORD(2, 2), &w) == 0) {
        while (GetTickCount64() - g_alive < 5000) {
            struct sockaddr_in me, from;
            int fl = sizeof from, n;
            char buf[512];
            fd_set rd;
            struct timeval tv = { 1, 0 };
            if (s == INVALID_SOCKET) {
                memset(&me, 0, sizeof me);
                me.sin_family = AF_INET;
                me.sin_port = htons(PORT);
                s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                if (s != INVALID_SOCKET && bind(s, (struct sockaddr *)&me, sizeof me) != 0) {
                    closesocket(s);
                    s = INVALID_SOCKET;
                }
                if (s == INVALID_SOCKET) { Sleep(1000); continue; }
            }
            FD_ZERO(&rd);
            FD_SET(s, &rd);
            if (select(0, &rd, NULL, NULL, &tv) <= 0) continue;
            n = recvfrom(s, buf, sizeof buf, 0, (struct sockaddr *)&from, &fl);
            if (n >= QLEN && memcmp(buf, QUERY, sizeof QUERY - 1) == 0) {
                char line[80], out[QLEN];
                get_line("sdmp_lan_host.txt", line, sizeof line);
                if (line[0]) {
                    _snprintf(out, sizeof out, REPLY "%08x %s", id, line);
                    out[sizeof out - 1] = 0;
                    sendto(s, out, (int)strlen(out), 0, (struct sockaddr *)&from, fl);
                }
            }
        }
        if (s != INVALID_SOCKET) closesocket(s);
        WSACleanup();
    }
    InterlockedExchange(&g_hosting, 0);
    return 0;
}

static IP_ADAPTER_ADDRESSES *adapters(void)
{
    ULONG len = 32768, r;
    int tries;
    for (tries = 0; tries < 3; tries++) {
        IP_ADAPTER_ADDRESSES *a = (IP_ADAPTER_ADDRESSES *)HeapAlloc(GetProcessHeap(), 0, len);
        if (!a) return NULL;
        r = GetAdaptersAddresses(AF_INET, GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_SKIP_ANYCAST |
                                 GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, NULL, a, &len);
        if (r == NO_ERROR) return a;
        HeapFree(GetProcessHeap(), 0, a);
        if (r != ERROR_BUFFER_OVERFLOW) return NULL;
    }
    return NULL;
}

static void ask(SOCKET s, unsigned long ip_net)
{
    struct sockaddr_in to;
    char q[QLEN];
    memset(q, 0, sizeof q);
    memcpy(q, QUERY, sizeof QUERY - 1);
    memset(&to, 0, sizeof to);
    to.sin_family = AF_INET;
    to.sin_port = htons(PORT);
    to.sin_addr.s_addr = ip_net;
    sendto(s, q, sizeof q, 0, (struct sockaddr *)&to, sizeof to);
}

static DWORD WINAPI find_thread(LPVOID a)
{
    WSADATA w;
    SOCKET s[MAXIF + 1];
    unsigned long bc[MAXIF + 1], target = INADDR_NONE;
    char ids[MAXHOST][9], out[4096] = "done\n", line[80];
    int ns = 0, found = 0, i, round = 0;
    ULONGLONG t0, now;
    IP_ADAPTER_ADDRESSES *ad, *p;
    (void)a;
    if (WSAStartup(MAKEWORD(2, 2), &w) != 0) goto done;
    get_line("sdmp_lan_target.txt", line, sizeof line);
    if (line[0]) target = inet_addr(line);
    /* s[0] goes anywhere (this PC and the target), the rest one per network */
    s[0] = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    bc[0] = htonl(INADDR_LOOPBACK);
    if (s[0] != INVALID_SOCKET) ns = 1;
    ad = adapters();
    for (p = ad; p && ns; p = p->Next) {
        IP_ADAPTER_UNICAST_ADDRESS *u;
        if (p->OperStatus != IfOperStatusUp || p->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
        for (u = p->FirstUnicastAddress; u && ns <= MAXIF; u = u->Next) {
            struct sockaddr_in me = *(struct sockaddr_in *)u->Address.lpSockaddr;
            BOOL yes = TRUE;
            unsigned long mask = u->OnLinkPrefixLength ? 0xFFFFFFFFu << (32 - u->OnLinkPrefixLength) : 0;
            SOCKET k = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (k == INVALID_SOCKET) continue;
            me.sin_port = 0;
            setsockopt(k, SOL_SOCKET, SO_BROADCAST, (char *)&yes, sizeof yes);
            if (bind(k, (struct sockaddr *)&me, sizeof me) != 0) { closesocket(k); continue; }
            bc[ns] = me.sin_addr.s_addr | ~htonl(mask);
            s[ns++] = k;
        }
    }
    if (ad) HeapFree(GetProcessHeap(), 0, ad);
    t0 = GetTickCount64();
    while (ns && (now = GetTickCount64()) - t0 < 1500) {
        fd_set rd;
        struct timeval tv = { 0, 50000 };
        if (round < 3 && now - t0 >= (ULONGLONG)round * 400) {
            round++;
            ask(s[0], bc[0]);
            if (target != INADDR_NONE && target != 0) ask(s[0], target);
            for (i = 1; i < ns; i++) { ask(s[i], bc[i]); ask(s[i], INADDR_BROADCAST); }
        }
        FD_ZERO(&rd);
        for (i = 0; i < ns; i++) FD_SET(s[i], &rd);
        if (select(0, &rd, NULL, NULL, &tv) <= 0) continue;
        for (i = 0; i < ns; i++) {
            struct sockaddr_in from;
            int fl = sizeof from, n, j, k;
            char buf[512], *txt;
            size_t used;
            if (!FD_ISSET(s[i], &rd)) continue;
            n = recvfrom(s[i], buf, sizeof buf - 1, 0, (struct sockaddr *)&from, &fl);
            if (n < (int)sizeof REPLY - 1 + 10 || memcmp(buf, REPLY, sizeof REPLY - 1) != 0) continue;
            buf[n] = 0;
            for (k = 0; buf[k]; k++) if (buf[k] < 32 || buf[k] > 126) { buf[k] = 0; break; }
            if (k < (int)sizeof REPLY - 1 + 10) continue;
            txt = buf + sizeof REPLY - 1;
            txt[8] = 0;
            /* one host answers on every address it has: keep the first */
            for (j = 0; j < found; j++) if (strcmp(ids[j], txt) == 0) break;
            if (j < found || found >= MAXHOST) continue;
            strcpy(ids[found++], txt);
            txt[9 + 80] = 0;
            used = strlen(out);
            _snprintf(out + used, sizeof out - used - 1, "%s\t%s\n", inet_ntoa(from.sin_addr), txt + 9);
            out[sizeof out - 1] = 0;
        }
    }
    for (i = 0; i < ns; i++) closesocket(s[i]);
    WSACleanup();
done:
    put_file("sdmp_lan_found.txt", out);
    InterlockedExchange(&g_finding, 0);
    return 0;
}

static void start(volatile LONG *flag, LPTHREAD_START_ROUTINE fn)
{
    HANDLE h;
    if (InterlockedCompareExchange(flag, 1, 0) != 0) return;
    h = CreateThread(NULL, 0, fn, NULL, 0, NULL);
    if (h) CloseHandle(h); else InterlockedExchange(flag, 0);
}

API sdmp_host(void *L) { (void)L; g_alive = GetTickCount64(); start(&g_hosting, host_thread); return 0; }
API sdmp_find(void *L) { (void)L; start(&g_finding, find_thread); return 0; }

API sdmp_ips(void *L)
{
    WSADATA w;
    char out[4096] = "";
    IP_ADAPTER_ADDRESSES *ad, *p;
    (void)L;
    if (WSAStartup(MAKEWORD(2, 2), &w) != 0) return 0;
    ad = adapters();
    for (p = ad; p; p = p->Next) {
        IP_ADAPTER_UNICAST_ADDRESS *u;
        char desc[128] = "";
        if (p->OperStatus != IfOperStatusUp || p->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
        WideCharToMultiByte(CP_UTF8, 0, p->Description, -1, desc, sizeof desc, NULL, NULL);
        desc[sizeof desc - 1] = 0;
        for (u = p->FirstUnicastAddress; u; u = u->Next) {
            struct sockaddr_in *me = (struct sockaddr_in *)u->Address.lpSockaddr;
            size_t used = strlen(out);
            if (sizeof out - used < 200) break;
            _snprintf(out + used, sizeof out - used - 1, "%s\t%d\t%s\n", inet_ntoa(me->sin_addr),
                      p->FirstGatewayAddress != NULL, desc);
        }
    }
    if (ad) HeapFree(GetProcessHeap(), 0, ad);
    WSACleanup();
    put_file("sdmp_lan_ips.txt", out);
    return 0;
}

API sdmp_clip(void *L)
{
    char ip[32] = "";
    (void)L;
    if (OpenClipboard(NULL)) {
        HANDLE h = GetClipboardData(CF_TEXT);
        const char *t = h ? (const char *)GlobalLock(h) : NULL;
        if (t) {
            size_t max = GlobalSize(h), i = 0, n = 0;
            unsigned a, b, c, d, port = 7777;
            int used = 0;
            while (i < max && (t[i] == ' ' || t[i] == '\t' || t[i] == '\r' || t[i] == '\n')) i++;
            while (i < max && n < sizeof ip - 1 && ((t[i] >= '0' && t[i] <= '9') || t[i] == '.' || t[i] == ':')) ip[n++] = t[i++];
            ip[n] = 0;
            while (i < max && (t[i] == ' ' || t[i] == '\t' || t[i] == '\r' || t[i] == '\n')) i++;
            if (i < max && t[i] != 0) ip[0] = 0;          /* something else is in there too */
            if (sscanf(ip, "%3u.%3u.%3u.%3u%n", &a, &b, &c, &d, &used) != 4 || a == 0 || a > 223 || b > 255 || c > 255 || d > 255 ||
                (ip[used] && (sscanf(ip + used, ":%5u%n", &port, &used) != 1 || port == 0 || port > 65535 || strchr(ip, ':')[used] != 0)))
                ip[0] = 0;
            GlobalUnlock(h);
        }
        CloseClipboard();
    }
    put_file("sdmp_lan_clip.txt", ip);
    return 0;
}
