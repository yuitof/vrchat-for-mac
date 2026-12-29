// SPDX-License-Identifier: MIT
// A DirectShow camera for Windows programs in the guest. It offers a few sizes in RGB32 and RGB24 on a capture and a
// preview pin of its own, so that Wine needs no conversion between its capture filter and the game (docs/camera.md).
//
// vfm-proton registers it with regsvr32 at each start of the game. That also reads the list of the Mac's cameras and
// makes each one an instance in the registry's category of video inputs, with its name and the value VfmPort. While a
// program streams, the filter is connected to that port on 127.0.0.1 (vfm-camera.c). It sends the width and height as
// little-endian 16-bit numbers and the pictures per second as a byte. Then it reads pictures: rows of BGR from the top.
#define COBJMACROS
#define INITGUID
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <initguid.h>
#include <cguid.h>
#include <dshow.h>
#include <dvdmedia.h>
#include <olectl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

DEFINE_GUID(CLSID_VfmWebcam, 0x5d1a6a0e, 0x37c4, 0x4d5b, 0x9c, 0x2e, 0x71, 0x0b, 0x4e, 0x86, 0xf3, 0x5a);

// What VRChat asks for at its own qualities (ADR-0080). The first is the default, and the most that the VMM accepts.
static const struct size { LONG width, height; } SIZES[] = {{800, 600}, {640, 480}, {320, 240}, {176, 144}};
// Each size in RGB32 and in RGB24.
enum { TYPES = 2 * ARRAYSIZE(SIZES), PINS = 2 };
enum { LIST_PORT = 4109, FIRST_CAMERA_PORT = 4110, MAX_CAMERAS = 10, LABEL_BYTES = 32 };
enum { PIECE_BYTES = 1 << 17, SLICE_MS = 100, SECOND_MS = 1000, PATIENCE_MS = 10000 };
// 30 pictures per second to 1. A program chooses the rate with the type's AvgTimePerFrame.
static const REFERENCE_TIME SECOND = 10000000, SHORTEST_FRAME = 10000000 / 30, LONGEST_FRAME = 10000000;

static HINSTANCE instance;
static LONG objects;

struct filter;
struct pin {
    IPin IPin_iface;
    IAMStreamConfig IAMStreamConfig_iface;
    IKsPropertySet IKsPropertySet_iface;
    struct filter *filter;
    const WCHAR *name;
    const GUID *category;
    IPin *peer;
    IMemInputPin *input;
    IMemAllocator *allocator;
    AM_MEDIA_TYPE type;       // of the connection, or the one set with SetFormat
    bool type_set;
};
struct filter {
    IBaseFilter IBaseFilter_iface;
    IPersistPropertyBag IPersistPropertyBag_iface;
    LONG refs;
    CRITICAL_SECTION lock;
    IFilterGraph *graph;      // not counted, as DirectShow asks
    IReferenceClock *clock;
    WCHAR name[128];
    FILTER_STATE state;
    REFERENCE_TIME start;
    USHORT port;
    struct pin pins[PINS];
    HANDLE thread, stop;
};

// ---- Media types

static unsigned row_bytes(LONG width, unsigned bits) { return ((unsigned)width * bits / 8 + 3) & ~3u; }

static void fill_type(AM_MEDIA_TYPE *type, VIDEOINFOHEADER *info, int index) {
    const struct size *size = &SIZES[index / 2];
    unsigned bits = index % 2 ? 24 : 32;
    memset(type, 0, sizeof(*type));
    memset(info, 0, sizeof(*info));
    info->bmiHeader.biSize = sizeof(info->bmiHeader);
    info->bmiHeader.biWidth = size->width;
    info->bmiHeader.biHeight = size->height;
    info->bmiHeader.biPlanes = 1;
    info->bmiHeader.biBitCount = (WORD)bits;
    info->bmiHeader.biCompression = BI_RGB;
    info->bmiHeader.biSizeImage = row_bytes(size->width, bits) * (DWORD)size->height;
    info->AvgTimePerFrame = SHORTEST_FRAME;
    info->dwBitRate = (DWORD)(info->bmiHeader.biSizeImage * 8 * SECOND / SHORTEST_FRAME);
    type->majortype = MEDIATYPE_Video;
    type->subtype = bits == 32 ? MEDIASUBTYPE_RGB32 : MEDIASUBTYPE_RGB24;
    type->bFixedSizeSamples = TRUE;
    type->lSampleSize = info->bmiHeader.biSizeImage;
    type->formattype = FORMAT_VideoInfo;
    type->cbFormat = sizeof(*info);
    type->pbFormat = (BYTE *)info;
}

static HRESULT copy_type(AM_MEDIA_TYPE *to, const AM_MEDIA_TYPE *from) {
    *to = *from;
    to->pUnk = NULL;
    to->pbFormat = NULL;
    if (!from->cbFormat) return S_OK;
    to->pbFormat = CoTaskMemAlloc(from->cbFormat);
    if (!to->pbFormat) { to->cbFormat = 0; return E_OUTOFMEMORY; }
    memcpy(to->pbFormat, from->pbFormat, from->cbFormat);
    return S_OK;
}

static void clear_type(AM_MEDIA_TYPE *type) {
    CoTaskMemFree(type->pbFormat);
    memset(type, 0, sizeof(*type));
}

static AM_MEDIA_TYPE *new_type(int index) {
    AM_MEDIA_TYPE type, *copy = CoTaskMemAlloc(sizeof(*copy));
    VIDEOINFOHEADER info;
    fill_type(&type, &info, index);
    if (copy && FAILED(copy_type(copy, &type))) { CoTaskMemFree(copy); copy = NULL; }
    return copy;
}

// The index of an offered type that this one describes, or -1.
static int offered(const AM_MEDIA_TYPE *type) {
    if (!IsEqualGUID(&type->majortype, &MEDIATYPE_Video) || !IsEqualGUID(&type->formattype, &FORMAT_VideoInfo) ||
        type->cbFormat < sizeof(VIDEOINFOHEADER) || !type->pbFormat) return -1;
    const BITMAPINFOHEADER *bitmap = &((VIDEOINFOHEADER *)type->pbFormat)->bmiHeader;
    if (bitmap->biCompression != BI_RGB) return -1;
    for (int i = 0; i < TYPES; i++) {
        const struct size *size = &SIZES[i / 2];
        if (bitmap->biWidth == size->width && abs(bitmap->biHeight) == size->height && bitmap->biBitCount == (i % 2 ? 24 : 32) &&
            IsEqualGUID(&type->subtype, i % 2 ? &MEDIASUBTYPE_RGB24 : &MEDIASUBTYPE_RGB32)) return i;
    }
    return -1;
}

// The time between two pictures of an offered type.
static REFERENCE_TIME frame_time(const AM_MEDIA_TYPE *type) {
    REFERENCE_TIME frame = ((VIDEOINFOHEADER *)type->pbFormat)->AvgTimePerFrame;
    if (frame < SHORTEST_FRAME) return SHORTEST_FRAME;
    return frame > LONGEST_FRAME ? LONGEST_FRAME : frame;
}

// Copy an offered type that a program made, with the sizes and a rate that the pictures will have.
static HRESULT copy_offered(AM_MEDIA_TYPE *to, const AM_MEDIA_TYPE *from) {
    HRESULT hr = copy_type(to, from);
    if (FAILED(hr)) return hr;
    VIDEOINFOHEADER *info = (VIDEOINFOHEADER *)to->pbFormat;
    info->bmiHeader.biSizeImage = row_bytes(info->bmiHeader.biWidth, info->bmiHeader.biBitCount) * (DWORD)abs(info->bmiHeader.biHeight);
    info->AvgTimePerFrame = frame_time(to);
    to->lSampleSize = info->bmiHeader.biSizeImage;
    to->bFixedSizeSamples = TRUE;
    to->bTemporalCompression = FALSE;
    return S_OK;
}

// A connection may leave parts of the type open.
static bool allows(const AM_MEDIA_TYPE *wanted, const AM_MEDIA_TYPE *type) {
    if (!wanted) return true;
    if (!IsEqualGUID(&wanted->majortype, &GUID_NULL) && !IsEqualGUID(&wanted->majortype, &type->majortype)) return false;
    if (!IsEqualGUID(&wanted->subtype, &GUID_NULL) && !IsEqualGUID(&wanted->subtype, &type->subtype)) return false;
    return IsEqualGUID(&wanted->formattype, &GUID_NULL) || offered(wanted) == offered(type);
}

// ---- Pictures

static bool receive_all(SOCKET link, void *data, int size) {
    for (char *at = data; size;) {
        int n = recv(link, at, size, 0);
        if (n <= 0) return false;
        at += n;
        size -= n;
        // Each call costs Wine a request to its server, so let a large picture arrive in larger pieces.
        if (size > PIECE_BYTES) Sleep(1);
    }
    return true;
}

// The pictures to ask the VMM for.
struct pictures { int width, height, fps; };

static SOCKET connect_port(USHORT port) {
    SOCKET link = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // Short, so that Stop never waits long.
    DWORD timeout = SECOND_MS;
    if (link == INVALID_SOCKET) return link;
    setsockopt(link, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof(timeout));
    if (connect(link, (struct sockaddr *)&address, sizeof(address)) == 0) return link;
    closesocket(link);
    return INVALID_SOCKET;
}

static SOCKET open_camera(USHORT port, const struct pictures *wanted) {
    const char request[5] = {(char)wanted->width, (char)(wanted->width >> 8), (char)wanted->height, (char)(wanted->height >> 8), (char)wanted->fps};
    SOCKET link = connect_port(port);
    if (link == INVALID_SOCKET || send(link, request, sizeof(request), 0) == sizeof(request)) return link;
    closesocket(link);
    return INVALID_SOCKET;
}

// The connected pins' largest size and highest rate. A program normally connects one pin.
static struct pictures wanted_pictures(const struct filter *filter) {
    struct pictures wanted = {0};
    REFERENCE_TIME shortest = LONGEST_FRAME;
    for (int i = 0; i < PINS; i++) {
        const struct pin *pin = &filter->pins[i];
        if (!pin->input) continue;
        const BITMAPINFOHEADER *bitmap = &((VIDEOINFOHEADER *)pin->type.pbFormat)->bmiHeader;
        if (bitmap->biWidth > wanted.width) { wanted.width = bitmap->biWidth; wanted.height = abs(bitmap->biHeight); }
        if (frame_time(&pin->type) < shortest) shortest = frame_time(&pin->type);
    }
    wanted.fps = (int)((SECOND + shortest / 2) / shortest);
    return wanted;
}

// Write the picture in the pin's size and in the rows' order that its connection asks for. One more byte than the
// picture has must be readable.
static void draw(BYTE *out, const AM_MEDIA_TYPE *type, const BYTE *picture, const struct pictures *from) {
    const BITMAPINFOHEADER *bitmap = &((VIDEOINFOHEADER *)type->pbFormat)->bmiHeader;
    int width = bitmap->biWidth, height = abs(bitmap->biHeight), bytes = bitmap->biBitCount / 8;
    unsigned stride = row_bytes(width, bitmap->biBitCount), step = ((unsigned)from->width << 16) / (unsigned)width;
    for (int y = 0; y < height; y++) {
        BYTE *to = out + stride * (unsigned)(bitmap->biHeight > 0 ? height - 1 - y : y);
        const BYTE *row = picture + y * from->height / height * from->width * 3;
        for (int x = 0; x < width; x++, to += bytes) {
            const BYTE *pixel = row + ((unsigned)x * step >> 16) * 3;
            if (bytes == 4) {
                UINT32 color;
                memcpy(&color, pixel, 4);
                color |= 0xff000000;
                memcpy(to, &color, 4);
            } else memcpy(to, pixel, 3);
        }
    }
}

static void deliver(struct filter *filter, const BYTE *picture, const struct pictures *size) {
    REFERENCE_TIME time = 0;
    EnterCriticalSection(&filter->lock);
    bool running = filter->state == State_Running;
    if (filter->clock) IReferenceClock_GetTime(filter->clock, &time);
    time -= filter->start;
    LeaveCriticalSection(&filter->lock);
    // A camera has no pictures while it is paused.
    if (!running) return;
    if (time < 0) time = 0;
    // Connections do not change while the thread runs, so the pins need no lock.
    for (int i = 0; i < PINS; i++) {
        struct pin *pin = &filter->pins[i];
        IMediaSample *sample;
        BYTE *data;
        if (!pin->input || IMemAllocator_GetBuffer(pin->allocator, &sample, NULL, NULL, 0) != S_OK) continue;
        if (SUCCEEDED(IMediaSample_GetPointer(sample, &data)) && IMediaSample_GetSize(sample) >= (long)pin->type.lSampleSize) {
            REFERENCE_TIME end = time + frame_time(&pin->type);
            draw(data, &pin->type, picture, size);
            IMediaSample_SetActualDataLength(sample, (long)pin->type.lSampleSize);
            IMediaSample_SetTime(sample, &time, &end);
            IMediaSample_SetSyncPoint(sample, TRUE);
            IMemInputPin_Receive(pin->input, sample);
        }
        IMediaSample_Release(sample);
    }
}

static void deliver_black(struct filter *filter, BYTE *picture, const struct pictures *size) {
    memset(picture, 0, (size_t)(size->width * size->height * 3));
    deliver(filter, picture, size);
}

// Wait for the next picture, and show black meanwhile. The Mac can need seconds to start a camera, above all an iPhone's.
static bool await_picture(struct filter *filter, SOCKET link, BYTE *picture, const struct pictures *size) {
    for (int waited = SLICE_MS; waited <= PATIENCE_MS; waited += SLICE_MS) {
        struct timeval slice = {0, SLICE_MS * 1000};
        fd_set links;
        FD_ZERO(&links);
        FD_SET(link, &links);
        int ready = select(0, &links, NULL, NULL, &slice);
        if (ready) return ready > 0;
        if (WaitForSingleObject(filter->stop, 0) != WAIT_TIMEOUT) return false;
        if (waited % SECOND_MS == 0) deliver_black(filter, picture, size);
    }
    return false;
}

static DWORD WINAPI stream(void *data) {
    struct filter *filter = data;
    // Connections do not change while the thread runs.
    const struct pictures size = wanted_pictures(filter);
    const int bytes = size.width * size.height * 3;
    BYTE *picture = malloc((size_t)bytes + 1);
    SOCKET link = INVALID_SOCKET;
    WSADATA wsa;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    WSAStartup(MAKEWORD(2, 2), &wsa);
    while (picture && WaitForSingleObject(filter->stop, 0) == WAIT_TIMEOUT) {
        if (link == INVALID_SOCKET) link = open_camera(filter->port, &size);
        if (link != INVALID_SOCKET && await_picture(filter, link, picture, &size) && receive_all(link, picture, bytes)) {
            deliver(filter, picture, &size);
            continue;
        }
        // No camera, or it stopped: black, and another try in a second.
        if (link != INVALID_SOCKET) closesocket(link);
        link = INVALID_SOCKET;
        deliver_black(filter, picture, &size);
        WaitForSingleObject(filter->stop, SECOND_MS);
    }
    if (link != INVALID_SOCKET) closesocket(link);
    free(picture);
    WSACleanup();
    CoUninitialize();
    return 0;
}

// ---- Pins

static struct pin *from_pin(IPin *iface) { return CONTAINING_RECORD(iface, struct pin, IPin_iface); }
static struct pin *from_config(IAMStreamConfig *iface) { return CONTAINING_RECORD(iface, struct pin, IAMStreamConfig_iface); }
static struct pin *from_set(IKsPropertySet *iface) { return CONTAINING_RECORD(iface, struct pin, IKsPropertySet_iface); }

// A pin with a type that a program chose offers only this one, as a camera does on Windows. Wine's sample grabber connects
// the pin again with the first type that it offers.
static bool has_type(const struct pin *pin) { return pin->type_set || pin->peer; }

struct type_enum { IEnumMediaTypes IEnumMediaTypes_iface; LONG refs; ULONG at; struct pin *pin; };
struct pin_enum { IEnumPins IEnumPins_iface; LONG refs; ULONG at; struct filter *filter; };
static HRESULT new_type_enum(struct pin *pin, ULONG at, IEnumMediaTypes **out);
static HRESULT new_pin_enum(struct filter *filter, ULONG at, IEnumPins **out);
static AM_MEDIA_TYPE *pin_type(struct pin *pin, int index);

static HRESULT WINAPI pin_QueryInterface(IPin *iface, REFIID iid, void **out) {
    struct pin *pin = from_pin(iface);
    if (IsEqualGUID(iid, &IID_IUnknown) || IsEqualGUID(iid, &IID_IPin)) *out = iface;
    else if (IsEqualGUID(iid, &IID_IAMStreamConfig)) *out = &pin->IAMStreamConfig_iface;
    else if (IsEqualGUID(iid, &IID_IKsPropertySet)) *out = &pin->IKsPropertySet_iface;
    else { *out = NULL; return E_NOINTERFACE; }
    IPin_AddRef(iface);
    return S_OK;
}
static ULONG WINAPI pin_AddRef(IPin *iface) { return IBaseFilter_AddRef(&from_pin(iface)->filter->IBaseFilter_iface); }
static ULONG WINAPI pin_Release(IPin *iface) { return IBaseFilter_Release(&from_pin(iface)->filter->IBaseFilter_iface); }

static void drop_connection(struct pin *pin) {
    if (pin->allocator) IMemAllocator_Release(pin->allocator);
    if (pin->input) IMemInputPin_Release(pin->input);
    if (pin->peer) IPin_Release(pin->peer);
    pin->allocator = NULL;
    pin->input = NULL;
    pin->peer = NULL;
}

static HRESULT choose_allocator(struct pin *pin) {
    ALLOCATOR_PROPERTIES wanted = {0}, actual;
    HRESULT hr;
    IMemInputPin_GetAllocatorRequirements(pin->input, &wanted);
    if (wanted.cBuffers < 4) wanted.cBuffers = 4;
    if (wanted.cbBuffer < (long)pin->type.lSampleSize) wanted.cbBuffer = (long)pin->type.lSampleSize;
    if (wanted.cbAlign < 1) wanted.cbAlign = 1;
    for (int own = 0; own < 2; own++) {
        hr = own ? CoCreateInstance(&CLSID_MemoryAllocator, NULL, CLSCTX_INPROC_SERVER, &IID_IMemAllocator, (void **)&pin->allocator)
                 : IMemInputPin_GetAllocator(pin->input, &pin->allocator);
        if (FAILED(hr)) { pin->allocator = NULL; continue; }
        if (SUCCEEDED(hr = IMemAllocator_SetProperties(pin->allocator, &wanted, &actual)) &&
            SUCCEEDED(hr = IMemInputPin_NotifyAllocator(pin->input, pin->allocator, FALSE))) return S_OK;
        IMemAllocator_Release(pin->allocator);
        pin->allocator = NULL;
    }
    return hr;
}

static HRESULT WINAPI pin_Connect(IPin *iface, IPin *peer, const AM_MEDIA_TYPE *wanted) {
    struct pin *pin = from_pin(iface);
    struct filter *filter = pin->filter;
    AM_MEDIA_TYPE set = {0};
    HRESULT hr = VFW_E_NO_ACCEPTABLE_TYPES;
    if (!peer) return E_POINTER;
    EnterCriticalSection(&filter->lock);
    if (pin->peer) hr = VFW_E_ALREADY_CONNECTED;
    else if (filter->state != State_Stopped) hr = VFW_E_NOT_STOPPED;
    else if (SUCCEEDED(hr = pin->type_set ? copy_type(&set, &pin->type) : S_OK)) {
        hr = VFW_E_NO_ACCEPTABLE_TYPES;
        for (int i = 0; i < TYPES && !pin->peer; i++) {
            AM_MEDIA_TYPE type;
            VIDEOINFOHEADER info;
            fill_type(&type, &info, i);
            if ((pin->type_set && offered(&set) != i) || !allows(wanted, &type)) continue;
            // Take a whole type as it was given, with its rate and its rows' order.
            const AM_MEDIA_TYPE *use = wanted && offered(wanted) == i ? wanted : pin->type_set ? &set : &type;
            if (FAILED(hr = IPin_ReceiveConnection(peer, iface, use))) continue;
            clear_type(&pin->type);
            hr = copy_offered(&pin->type, use);
            pin->peer = peer;
            IPin_AddRef(peer);
            if (SUCCEEDED(hr)) hr = IPin_QueryInterface(peer, &IID_IMemInputPin, (void **)&pin->input);
            if (SUCCEEDED(hr)) hr = choose_allocator(pin);
            if (SUCCEEDED(hr)) break;
            IPin_Disconnect(peer);
            drop_connection(pin);
            clear_type(&pin->type);
            if (pin->type_set) copy_type(&pin->type, &set);
        }
        if (FAILED(hr)) hr = VFW_E_NO_ACCEPTABLE_TYPES;
    }
    clear_type(&set);
    LeaveCriticalSection(&filter->lock);
    return hr;
}
static HRESULT WINAPI pin_ReceiveConnection(IPin *iface, IPin *peer, const AM_MEDIA_TYPE *type) {
    (void)iface; (void)peer; (void)type;
    return E_UNEXPECTED;
}
static HRESULT WINAPI pin_Disconnect(IPin *iface) {
    struct pin *pin = from_pin(iface);
    HRESULT hr = S_FALSE;
    EnterCriticalSection(&pin->filter->lock);
    if (pin->filter->state != State_Stopped) hr = VFW_E_NOT_STOPPED;
    else if (pin->peer) { drop_connection(pin); hr = S_OK; }
    LeaveCriticalSection(&pin->filter->lock);
    return hr;
}
static HRESULT WINAPI pin_ConnectedTo(IPin *iface, IPin **out) {
    struct pin *pin = from_pin(iface);
    if (!out) return E_POINTER;
    EnterCriticalSection(&pin->filter->lock);
    *out = pin->peer;
    if (*out) IPin_AddRef(*out);
    LeaveCriticalSection(&pin->filter->lock);
    return *out ? S_OK : VFW_E_NOT_CONNECTED;
}
static HRESULT WINAPI pin_ConnectionMediaType(IPin *iface, AM_MEDIA_TYPE *out) {
    struct pin *pin = from_pin(iface);
    HRESULT hr = VFW_E_NOT_CONNECTED;
    memset(out, 0, sizeof(*out));
    EnterCriticalSection(&pin->filter->lock);
    if (pin->peer) hr = copy_type(out, &pin->type);
    LeaveCriticalSection(&pin->filter->lock);
    return hr;
}
static HRESULT WINAPI pin_QueryPinInfo(IPin *iface, PIN_INFO *info) {
    struct pin *pin = from_pin(iface);
    info->pFilter = &pin->filter->IBaseFilter_iface;
    IBaseFilter_AddRef(info->pFilter);
    info->dir = PINDIR_OUTPUT;
    wcscpy(info->achName, pin->name);
    return S_OK;
}
static HRESULT WINAPI pin_QueryDirection(IPin *iface, PIN_DIRECTION *out) { (void)iface; *out = PINDIR_OUTPUT; return S_OK; }
static HRESULT WINAPI pin_QueryId(IPin *iface, WCHAR **out) {
    const WCHAR *name = from_pin(iface)->name;
    size_t size = (wcslen(name) + 1) * sizeof(WCHAR);
    if (!(*out = CoTaskMemAlloc(size))) return E_OUTOFMEMORY;
    memcpy(*out, name, size);
    return S_OK;
}
static HRESULT WINAPI pin_QueryAccept(IPin *iface, const AM_MEDIA_TYPE *type) {
    struct pin *pin = from_pin(iface);
    int index = offered(type);
    EnterCriticalSection(&pin->filter->lock);
    bool accepts = index >= 0 && (!has_type(pin) || index == offered(&pin->type));
    LeaveCriticalSection(&pin->filter->lock);
    return accepts ? S_OK : S_FALSE;
}
static HRESULT WINAPI pin_EnumMediaTypes(IPin *iface, IEnumMediaTypes **out) { return new_type_enum(from_pin(iface), 0, out); }
static HRESULT WINAPI pin_QueryInternalConnections(IPin *iface, IPin **pins, ULONG *count) { (void)iface; (void)pins; (void)count; return E_NOTIMPL; }
static HRESULT WINAPI pin_EndOfStream(IPin *iface) { (void)iface; return E_UNEXPECTED; }
static HRESULT WINAPI pin_BeginFlush(IPin *iface) { (void)iface; return E_UNEXPECTED; }
static HRESULT WINAPI pin_EndFlush(IPin *iface) { (void)iface; return E_UNEXPECTED; }
static HRESULT WINAPI pin_NewSegment(IPin *iface, REFERENCE_TIME a, REFERENCE_TIME b, double rate) { (void)iface; (void)a; (void)b; (void)rate; return S_OK; }
static const IPinVtbl pin_vtbl = {
    pin_QueryInterface, pin_AddRef, pin_Release, pin_Connect, pin_ReceiveConnection, pin_Disconnect, pin_ConnectedTo,
    pin_ConnectionMediaType, pin_QueryPinInfo, pin_QueryDirection, pin_QueryId, pin_QueryAccept, pin_EnumMediaTypes,
    pin_QueryInternalConnections, pin_EndOfStream, pin_BeginFlush, pin_EndFlush, pin_NewSegment,
};

static HRESULT WINAPI config_QueryInterface(IAMStreamConfig *iface, REFIID iid, void **out) { return pin_QueryInterface(&from_config(iface)->IPin_iface, iid, out); }
static ULONG WINAPI config_AddRef(IAMStreamConfig *iface) { return pin_AddRef(&from_config(iface)->IPin_iface); }
static ULONG WINAPI config_Release(IAMStreamConfig *iface) { return pin_Release(&from_config(iface)->IPin_iface); }
static HRESULT WINAPI config_SetFormat(IAMStreamConfig *iface, AM_MEDIA_TYPE *type) {
    struct pin *pin = from_config(iface);
    HRESULT hr;
    EnterCriticalSection(&pin->filter->lock);
    if (pin->filter->state != State_Stopped) hr = VFW_E_NOT_STOPPED;
    else if (pin->peer) hr = VFW_E_ALREADY_CONNECTED;
    else if (!type) { clear_type(&pin->type); pin->type_set = false; hr = S_OK; }
    else if (offered(type) < 0) hr = VFW_E_INVALIDMEDIATYPE;
    else { clear_type(&pin->type); hr = copy_offered(&pin->type, type); pin->type_set = SUCCEEDED(hr); }
    LeaveCriticalSection(&pin->filter->lock);
    return hr;
}
static HRESULT WINAPI config_GetFormat(IAMStreamConfig *iface, AM_MEDIA_TYPE **out) {
    *out = pin_type(from_config(iface), 0);
    return *out ? S_OK : E_OUTOFMEMORY;
}
static HRESULT WINAPI config_GetNumberOfCapabilities(IAMStreamConfig *iface, int *count, int *size) {
    (void)iface;
    *count = TYPES;
    *size = sizeof(VIDEO_STREAM_CONFIG_CAPS);
    return S_OK;
}
static HRESULT WINAPI config_GetStreamCaps(IAMStreamConfig *iface, int index, AM_MEDIA_TYPE **type, BYTE *data) {
    (void)iface;
    if (index < 0) return E_INVALIDARG;
    if (index >= TYPES) return S_FALSE;
    if (type && !(*type = new_type(index))) return E_OUTOFMEMORY;
    if (data) {
        const LONG pixels = SIZES[index / 2].width * SIZES[index / 2].height, bits = index % 2 ? 24 : 32;
        const SIZE size = {SIZES[index / 2].width, SIZES[index / 2].height};
        VIDEO_STREAM_CONFIG_CAPS caps = {.guid = FORMAT_VideoInfo, .InputSize = size, .MinCroppingSize = size, .MaxCroppingSize = size,
            .CropGranularityX = 1, .CropGranularityY = 1, .CropAlignX = 1, .CropAlignY = 1, .MinOutputSize = size, .MaxOutputSize = size,
            .OutputGranularityX = 1, .OutputGranularityY = 1, .MinFrameInterval = SHORTEST_FRAME, .MaxFrameInterval = LONGEST_FRAME,
            .MinBitsPerSecond = pixels * bits, .MaxBitsPerSecond = pixels * bits * 30};
        memcpy(data, &caps, sizeof(caps));
    }
    return S_OK;
}
static const IAMStreamConfigVtbl config_vtbl = {
    config_QueryInterface, config_AddRef, config_Release, config_SetFormat, config_GetFormat, config_GetNumberOfCapabilities, config_GetStreamCaps,
};

static HRESULT WINAPI set_QueryInterface(IKsPropertySet *iface, REFIID iid, void **out) { return pin_QueryInterface(&from_set(iface)->IPin_iface, iid, out); }
static ULONG WINAPI set_AddRef(IKsPropertySet *iface) { return pin_AddRef(&from_set(iface)->IPin_iface); }
static ULONG WINAPI set_Release(IKsPropertySet *iface) { return pin_Release(&from_set(iface)->IPin_iface); }
static HRESULT WINAPI set_Get(IKsPropertySet *iface, REFGUID set, DWORD id, void *in, DWORD in_size, void *data, DWORD size, DWORD *got) {
    (void)in; (void)in_size;
    if (!IsEqualGUID(set, &AMPROPSETID_Pin)) return E_PROP_SET_UNSUPPORTED;
    if (id != 0) return E_PROP_ID_UNSUPPORTED;     // AMPROPERTY_PIN_CATEGORY
    if (got) *got = sizeof(GUID);
    if (!data) return S_OK;
    if (size < sizeof(GUID)) return E_UNEXPECTED;
    memcpy(data, from_set(iface)->category, sizeof(GUID));
    return S_OK;
}
static HRESULT WINAPI set_Set(IKsPropertySet *iface, REFGUID set, DWORD id, void *in, DWORD in_size, void *data, DWORD size) {
    (void)iface; (void)set; (void)id; (void)in; (void)in_size; (void)data; (void)size;
    return E_NOTIMPL;
}
static HRESULT WINAPI set_QuerySupported(IKsPropertySet *iface, REFGUID set, DWORD id, DWORD *support) {
    (void)iface;
    if (!IsEqualGUID(set, &AMPROPSETID_Pin)) return E_PROP_SET_UNSUPPORTED;
    if (id != 0) return E_PROP_ID_UNSUPPORTED;
    if (support) *support = 1;                     // KSPROPERTY_SUPPORT_GET
    return S_OK;
}
// strmif.h and dsound.h put Get and Set of this interface in a different order. DirectShow uses the one of strmif.h.
static const IKsPropertySetVtbl set_vtbl = {
    .QueryInterface = set_QueryInterface, .AddRef = set_AddRef, .Release = set_Release, .Set = set_Set, .Get = set_Get,
    .QuerySupported = set_QuerySupported,
};

// ---- Enumerators

static struct type_enum *from_types(IEnumMediaTypes *iface) { return CONTAINING_RECORD(iface, struct type_enum, IEnumMediaTypes_iface); }
static HRESULT WINAPI types_QueryInterface(IEnumMediaTypes *iface, REFIID iid, void **out) {
    *out = NULL;
    if (!IsEqualGUID(iid, &IID_IUnknown) && !IsEqualGUID(iid, &IID_IEnumMediaTypes)) return E_NOINTERFACE;
    *out = iface;
    IEnumMediaTypes_AddRef(iface);
    return S_OK;
}
static ULONG WINAPI types_AddRef(IEnumMediaTypes *iface) { return (ULONG)InterlockedIncrement(&from_types(iface)->refs); }
static ULONG WINAPI types_Release(IEnumMediaTypes *iface) {
    struct type_enum *types = from_types(iface);
    ULONG refs = (ULONG)InterlockedDecrement(&types->refs);
    if (!refs) { IPin_Release(&types->pin->IPin_iface); free(types); }
    return refs;
}
static ULONG type_count(struct pin *pin) {
    EnterCriticalSection(&pin->filter->lock);
    ULONG count = has_type(pin) ? 1 : TYPES;
    LeaveCriticalSection(&pin->filter->lock);
    return count;
}

// The type that was chosen, or the offered one with an index.
static AM_MEDIA_TYPE *pin_type(struct pin *pin, int index) {
    AM_MEDIA_TYPE *type;
    EnterCriticalSection(&pin->filter->lock);
    if (has_type(pin)) {
        type = CoTaskMemAlloc(sizeof(*type));
        if (type && FAILED(copy_type(type, &pin->type))) { CoTaskMemFree(type); type = NULL; }
    } else type = new_type(index);
    LeaveCriticalSection(&pin->filter->lock);
    return type;
}

static HRESULT WINAPI types_Next(IEnumMediaTypes *iface, ULONG count, AM_MEDIA_TYPE **out, ULONG *got) {
    struct type_enum *types = from_types(iface);
    ULONG n = 0;
    while (n < count && types->at < type_count(types->pin) && (out[n] = pin_type(types->pin, (int)types->at))) { n++; types->at++; }
    if (got) *got = n;
    return n == count ? S_OK : S_FALSE;
}
static HRESULT WINAPI types_Skip(IEnumMediaTypes *iface, ULONG count) {
    struct type_enum *types = from_types(iface);
    ULONG all = type_count(types->pin), left = all > types->at ? all - types->at : 0;
    types->at += count > left ? left : count;
    return count > left ? S_FALSE : S_OK;
}
static HRESULT WINAPI types_Reset(IEnumMediaTypes *iface) { from_types(iface)->at = 0; return S_OK; }
static HRESULT WINAPI types_Clone(IEnumMediaTypes *iface, IEnumMediaTypes **out) { return new_type_enum(from_types(iface)->pin, from_types(iface)->at, out); }
static const IEnumMediaTypesVtbl types_vtbl = {types_QueryInterface, types_AddRef, types_Release, types_Next, types_Skip, types_Reset, types_Clone};
static HRESULT new_type_enum(struct pin *pin, ULONG at, IEnumMediaTypes **out) {
    struct type_enum *types = calloc(1, sizeof(*types));
    if (!types) return E_OUTOFMEMORY;
    *types = (struct type_enum){{(void *)&types_vtbl}, 1, at, pin};
    IPin_AddRef(&pin->IPin_iface);
    *out = &types->IEnumMediaTypes_iface;
    return S_OK;
}

static struct pin_enum *from_pins(IEnumPins *iface) { return CONTAINING_RECORD(iface, struct pin_enum, IEnumPins_iface); }
static HRESULT WINAPI pins_QueryInterface(IEnumPins *iface, REFIID iid, void **out) {
    *out = NULL;
    if (!IsEqualGUID(iid, &IID_IUnknown) && !IsEqualGUID(iid, &IID_IEnumPins)) return E_NOINTERFACE;
    *out = iface;
    IEnumPins_AddRef(iface);
    return S_OK;
}
static ULONG WINAPI pins_AddRef(IEnumPins *iface) { return (ULONG)InterlockedIncrement(&from_pins(iface)->refs); }
static ULONG WINAPI pins_Release(IEnumPins *iface) {
    struct pin_enum *pins = from_pins(iface);
    ULONG refs = (ULONG)InterlockedDecrement(&pins->refs);
    if (!refs) { IBaseFilter_Release(&pins->filter->IBaseFilter_iface); free(pins); }
    return refs;
}
static HRESULT WINAPI pins_Next(IEnumPins *iface, ULONG count, IPin **out, ULONG *got) {
    struct pin_enum *pins = from_pins(iface);
    ULONG n = 0;
    for (; n < count && pins->at < PINS; n++) {
        out[n] = &pins->filter->pins[pins->at++].IPin_iface;
        IPin_AddRef(out[n]);
    }
    if (got) *got = n;
    return n == count ? S_OK : S_FALSE;
}
static HRESULT WINAPI pins_Skip(IEnumPins *iface, ULONG count) {
    struct pin_enum *pins = from_pins(iface);
    if (count > PINS - pins->at) { pins->at = PINS; return S_FALSE; }
    pins->at += count;
    return S_OK;
}
static HRESULT WINAPI pins_Reset(IEnumPins *iface) { from_pins(iface)->at = 0; return S_OK; }
static HRESULT WINAPI pins_Clone(IEnumPins *iface, IEnumPins **out) { return new_pin_enum(from_pins(iface)->filter, from_pins(iface)->at, out); }
static const IEnumPinsVtbl pins_vtbl = {pins_QueryInterface, pins_AddRef, pins_Release, pins_Next, pins_Skip, pins_Reset, pins_Clone};
static HRESULT new_pin_enum(struct filter *filter, ULONG at, IEnumPins **out) {
    struct pin_enum *pins = calloc(1, sizeof(*pins));
    if (!pins) return E_OUTOFMEMORY;
    *pins = (struct pin_enum){{(void *)&pins_vtbl}, 1, at, filter};
    IBaseFilter_AddRef(&filter->IBaseFilter_iface);
    *out = &pins->IEnumPins_iface;
    return S_OK;
}

// ---- The filter

static struct filter *from_filter(IBaseFilter *iface) { return CONTAINING_RECORD(iface, struct filter, IBaseFilter_iface); }
static struct filter *from_bag(IPersistPropertyBag *iface) { return CONTAINING_RECORD(iface, struct filter, IPersistPropertyBag_iface); }

static HRESULT WINAPI filter_QueryInterface(IBaseFilter *iface, REFIID iid, void **out) {
    if (IsEqualGUID(iid, &IID_IUnknown) || IsEqualGUID(iid, &IID_IPersist) || IsEqualGUID(iid, &IID_IMediaFilter) ||
        IsEqualGUID(iid, &IID_IBaseFilter)) *out = iface;
    else if (IsEqualGUID(iid, &IID_IPersistPropertyBag)) *out = &from_filter(iface)->IPersistPropertyBag_iface;
    else { *out = NULL; return E_NOINTERFACE; }
    IBaseFilter_AddRef(iface);
    return S_OK;
}
static ULONG WINAPI filter_AddRef(IBaseFilter *iface) { return (ULONG)InterlockedIncrement(&from_filter(iface)->refs); }

static void stop_stream(struct filter *filter) {
    if (!filter->thread) return;
    SetEvent(filter->stop);
    // GetBuffer returns at once when the allocator is no longer committed.
    for (int i = 0; i < PINS; i++) if (filter->pins[i].allocator) IMemAllocator_Decommit(filter->pins[i].allocator);
    WaitForSingleObject(filter->thread, INFINITE);
    CloseHandle(filter->thread);
    filter->thread = NULL;
}

static ULONG WINAPI filter_Release(IBaseFilter *iface) {
    struct filter *filter = from_filter(iface);
    ULONG refs = (ULONG)InterlockedDecrement(&filter->refs);
    if (refs) return refs;
    stop_stream(filter);
    for (int i = 0; i < PINS; i++) { drop_connection(&filter->pins[i]); clear_type(&filter->pins[i].type); }
    if (filter->clock) IReferenceClock_Release(filter->clock);
    CloseHandle(filter->stop);
    DeleteCriticalSection(&filter->lock);
    free(filter);
    InterlockedDecrement(&objects);
    return 0;
}
static HRESULT WINAPI filter_GetClassID(IBaseFilter *iface, CLSID *out) { (void)iface; *out = CLSID_VfmWebcam; return S_OK; }
static HRESULT WINAPI filter_Stop(IBaseFilter *iface) {
    struct filter *filter = from_filter(iface);
    // Without the lock, which the thread may be waiting for. The state changes after it, because a stopped filter's pins
    // can be disconnected, and the thread uses them.
    stop_stream(filter);
    EnterCriticalSection(&filter->lock);
    filter->state = State_Stopped;
    LeaveCriticalSection(&filter->lock);
    return S_OK;
}
static HRESULT WINAPI filter_Pause(IBaseFilter *iface) {
    struct filter *filter = from_filter(iface);
    HRESULT hr = S_OK;
    EnterCriticalSection(&filter->lock);
    if (filter->state == State_Stopped) {
        bool connected = false;
        for (int i = 0; i < PINS; i++) if (filter->pins[i].allocator) { IMemAllocator_Commit(filter->pins[i].allocator); connected = true; }
        ResetEvent(filter->stop);
        if (connected && !(filter->thread = CreateThread(NULL, 0, stream, filter, 0, NULL))) hr = E_FAIL;
    }
    if (SUCCEEDED(hr)) filter->state = State_Paused;
    LeaveCriticalSection(&filter->lock);
    return hr;
}
static HRESULT WINAPI filter_Run(IBaseFilter *iface, REFERENCE_TIME start) {
    struct filter *filter = from_filter(iface);
    HRESULT hr = S_OK;
    EnterCriticalSection(&filter->lock);
    if (filter->state == State_Stopped) hr = filter_Pause(iface);
    if (SUCCEEDED(hr)) { filter->start = start; filter->state = State_Running; }
    LeaveCriticalSection(&filter->lock);
    return hr;
}
static HRESULT WINAPI filter_GetState(IBaseFilter *iface, DWORD timeout, FILTER_STATE *out) {
    (void)timeout;
    *out = from_filter(iface)->state;
    return *out == State_Paused ? VFW_S_CANT_CUE : S_OK;
}
static HRESULT WINAPI filter_SetSyncSource(IBaseFilter *iface, IReferenceClock *clock) {
    struct filter *filter = from_filter(iface);
    if (clock) IReferenceClock_AddRef(clock);
    EnterCriticalSection(&filter->lock);
    IReferenceClock *old = filter->clock;
    filter->clock = clock;
    LeaveCriticalSection(&filter->lock);
    if (old) IReferenceClock_Release(old);
    return S_OK;
}
static HRESULT WINAPI filter_GetSyncSource(IBaseFilter *iface, IReferenceClock **out) {
    struct filter *filter = from_filter(iface);
    EnterCriticalSection(&filter->lock);
    *out = filter->clock;
    if (*out) IReferenceClock_AddRef(*out);
    LeaveCriticalSection(&filter->lock);
    return S_OK;
}
static HRESULT WINAPI filter_EnumPins(IBaseFilter *iface, IEnumPins **out) { return new_pin_enum(from_filter(iface), 0, out); }
static HRESULT WINAPI filter_FindPin(IBaseFilter *iface, const WCHAR *id, IPin **out) {
    struct filter *filter = from_filter(iface);
    *out = NULL;
    for (int i = 0; i < PINS; i++) {
        if (wcscmp(id, filter->pins[i].name)) continue;
        *out = &filter->pins[i].IPin_iface;
        IPin_AddRef(*out);
        return S_OK;
    }
    return VFW_E_NOT_FOUND;
}
static HRESULT WINAPI filter_QueryFilterInfo(IBaseFilter *iface, FILTER_INFO *info) {
    struct filter *filter = from_filter(iface);
    wcscpy(info->achName, filter->name);
    info->pGraph = filter->graph;
    if (info->pGraph) IFilterGraph_AddRef(info->pGraph);
    return S_OK;
}
static HRESULT WINAPI filter_JoinFilterGraph(IBaseFilter *iface, IFilterGraph *graph, const WCHAR *name) {
    struct filter *filter = from_filter(iface);
    filter->graph = graph;
    _snwprintf(filter->name, ARRAYSIZE(filter->name) - 1, L"%ls", name ? name : L"");
    return S_OK;
}
static HRESULT WINAPI filter_QueryVendorInfo(IBaseFilter *iface, WCHAR **out) { (void)iface; (void)out; return E_NOTIMPL; }
static const IBaseFilterVtbl filter_vtbl = {
    filter_QueryInterface, filter_AddRef, filter_Release, filter_GetClassID, filter_Stop, filter_Pause, filter_Run, filter_GetState,
    filter_SetSyncSource, filter_GetSyncSource, filter_EnumPins, filter_FindPin, filter_QueryFilterInfo, filter_JoinFilterGraph,
    filter_QueryVendorInfo,
};

static HRESULT WINAPI bag_QueryInterface(IPersistPropertyBag *iface, REFIID iid, void **out) { return filter_QueryInterface(&from_bag(iface)->IBaseFilter_iface, iid, out); }
static ULONG WINAPI bag_AddRef(IPersistPropertyBag *iface) { return filter_AddRef(&from_bag(iface)->IBaseFilter_iface); }
static ULONG WINAPI bag_Release(IPersistPropertyBag *iface) { return filter_Release(&from_bag(iface)->IBaseFilter_iface); }
static HRESULT WINAPI bag_GetClassID(IPersistPropertyBag *iface, CLSID *out) { (void)iface; *out = CLSID_VfmWebcam; return S_OK; }
static HRESULT WINAPI bag_InitNew(IPersistPropertyBag *iface) { (void)iface; return S_OK; }
static HRESULT WINAPI bag_Load(IPersistPropertyBag *iface, IPropertyBag *bag, IErrorLog *log) {
    VARIANT port;
    V_VT(&port) = VT_I4;
    V_I4(&port) = 0;
    HRESULT hr = IPropertyBag_Read(bag, L"VfmPort", &port, log);
    if (FAILED(hr)) return hr;
    if (V_VT(&port) != VT_I4 || V_I4(&port) < 1 || V_I4(&port) > 65535) return E_INVALIDARG;
    from_bag(iface)->port = (USHORT)V_I4(&port);
    return S_OK;
}
static HRESULT WINAPI bag_Save(IPersistPropertyBag *iface, IPropertyBag *bag, BOOL clear, BOOL all) { (void)iface; (void)bag; (void)clear; (void)all; return E_NOTIMPL; }
static const IPersistPropertyBagVtbl bag_vtbl = {bag_QueryInterface, bag_AddRef, bag_Release, bag_GetClassID, bag_InitNew, bag_Load, bag_Save};

// ---- The DLL

static HRESULT WINAPI factory_QueryInterface(IClassFactory *iface, REFIID iid, void **out) {
    *out = NULL;
    if (!IsEqualGUID(iid, &IID_IUnknown) && !IsEqualGUID(iid, &IID_IClassFactory)) return E_NOINTERFACE;
    *out = iface;
    return S_OK;
}
static ULONG WINAPI factory_AddRef(IClassFactory *iface) { (void)iface; return 2; }
static ULONG WINAPI factory_Release(IClassFactory *iface) { (void)iface; return 1; }
static HRESULT WINAPI factory_CreateInstance(IClassFactory *iface, IUnknown *outer, REFIID iid, void **out) {
    static const WCHAR *const names[PINS] = {L"Capture", L"Preview"};
    static const GUID *const categories[PINS] = {&PIN_CATEGORY_CAPTURE, &PIN_CATEGORY_PREVIEW};
    (void)iface;
    *out = NULL;
    if (outer) return CLASS_E_NOAGGREGATION;
    struct filter *filter = calloc(1, sizeof(*filter));
    if (!filter) return E_OUTOFMEMORY;
    filter->IBaseFilter_iface.lpVtbl = (void *)&filter_vtbl;
    filter->IPersistPropertyBag_iface.lpVtbl = (void *)&bag_vtbl;
    filter->refs = 1;
    filter->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    InitializeCriticalSection(&filter->lock);
    for (int i = 0; i < PINS; i++) {
        struct pin *pin = &filter->pins[i];
        pin->IPin_iface.lpVtbl = (void *)&pin_vtbl;
        pin->IAMStreamConfig_iface.lpVtbl = (void *)&config_vtbl;
        pin->IKsPropertySet_iface.lpVtbl = (void *)&set_vtbl;
        pin->filter = filter;
        pin->name = names[i];
        pin->category = categories[i];
    }
    InterlockedIncrement(&objects);
    HRESULT hr = filter_QueryInterface(&filter->IBaseFilter_iface, iid, out);
    filter_Release(&filter->IBaseFilter_iface);
    return hr;
}
static HRESULT WINAPI factory_LockServer(IClassFactory *iface, BOOL lock) {
    (void)iface;
    if (lock) InterlockedIncrement(&objects); else InterlockedDecrement(&objects);
    return S_OK;
}
static const IClassFactoryVtbl factory_vtbl = {factory_QueryInterface, factory_AddRef, factory_Release, factory_CreateInstance, factory_LockServer};
static IClassFactory factory = {(void *)&factory_vtbl};

STDAPI DllGetClassObject(REFCLSID class, REFIID iid, void **out) {
    *out = NULL;
    return IsEqualGUID(class, &CLSID_VfmWebcam) ? factory_QueryInterface(&factory, iid, out) : CLASS_E_CLASSNOTAVAILABLE;
}
STDAPI DllCanUnloadNow(void) { return objects ? S_FALSE : S_OK; }

static LONG write_string(const WCHAR *key, const WCHAR *name, const WCHAR *value) {
    return RegSetKeyValueW(HKEY_LOCAL_MACHINE, key, name, REG_SZ, value, (DWORD)((wcslen(value) + 1) * sizeof(WCHAR)));
}
#define CLASS_ID L"{5D1A6A0E-37C4-4D5B-9C2E-710B4E86F35A}"
#define CLASS L"Software\\Classes\\CLSID\\" CLASS_ID
#define VIDEO_INPUTS L"Software\\Classes\\CLSID\\{860BB310-5D01-11D0-BD3B-00A0C911CE86}\\Instance"

static void remove_cameras(void) {
    for (int slot = 0; slot < MAX_CAMERAS; slot++) {
        WCHAR key[160];
        _snwprintf(key, ARRAYSIZE(key), VIDEO_INPUTS L"\\vfm-%d", slot);
        RegDeleteTreeW(HKEY_LOCAL_MACHINE, key);
    }
}

// Read the names of the Mac's cameras (docs/camera.md) and return their number, 0 without cameras.
static int read_list(char labels[MAX_CAMERAS][LABEL_BYTES]) {
    BYTE head[5];
    int count = 0;
    SOCKET link = connect_port(LIST_PORT);
    if (link == INVALID_SOCKET) return 0;
    if (receive_all(link, head, sizeof(head)) && !memcmp(head, "VFC\3", 4) && head[4] <= MAX_CAMERAS &&
        receive_all(link, labels, head[4] * LABEL_BYTES)) count = head[4];
    closesocket(link);
    return count;
}

static LONG add_cameras(void) {
    char labels[MAX_CAMERAS][LABEL_BYTES];
    LONG error = 0;
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    int count = read_list(labels);
    // The relay may just be starting again.
    for (int i = 0; i < 2 && !count; i++) { Sleep(SECOND_MS); count = read_list(labels); }
    WSACleanup();
    for (int slot = 0; slot < count && !error; slot++) {
        WCHAR key[160], path[32], name[LABEL_BYTES];
        DWORD port = (DWORD)(FIRST_CAMERA_PORT + slot);
        labels[slot][LABEL_BYTES - 1] = 0;
        if (!MultiByteToWideChar(CP_UTF8, 0, labels[slot], -1, name, ARRAYSIZE(name))) continue;
        _snwprintf(key, ARRAYSIZE(key), VIDEO_INPUTS L"\\vfm-%d", slot);
        _snwprintf(path, ARRAYSIZE(path), L"vfm-webcam-%d", slot);
        error = write_string(key, L"CLSID", CLASS_ID);
        if (!error) error = write_string(key, L"FriendlyName", name);
        if (!error) error = write_string(key, L"DevicePath", path);
        if (!error) error = RegSetKeyValueW(HKEY_LOCAL_MACHINE, key, L"VfmPort", REG_DWORD, &port, sizeof(port));
    }
    return error;
}

STDAPI DllRegisterServer(void) {
    WCHAR path[MAX_PATH];
    if (!GetModuleFileNameW(instance, path, MAX_PATH)) return SELFREG_E_CLASS;
    if (write_string(CLASS, NULL, L"VRChat for Mac camera") || write_string(CLASS L"\\InprocServer32", NULL, path) ||
        write_string(CLASS L"\\InprocServer32", L"ThreadingModel", L"Both")) return SELFREG_E_CLASS;
    remove_cameras();
    return add_cameras() ? SELFREG_E_CLASS : S_OK;
}
STDAPI DllUnregisterServer(void) {
    remove_cameras();
    LONG error = RegDeleteTreeW(HKEY_LOCAL_MACHINE, CLASS);
    return error && error != ERROR_FILE_NOT_FOUND ? SELFREG_E_CLASS : S_OK;
}

BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, void *reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        instance = module;
        DisableThreadLibraryCalls(module);
    }
    return TRUE;
}
