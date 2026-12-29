// SPDX-License-Identifier: MIT
// A DirectShow camera for Windows programs in the guest. It offers RGB32 and RGB24 on a capture and a preview pin of
// its own, so that Wine needs no conversion between its capture filter and the game (docs/camera.md).
//
// vfm-proton registers it with regsvr32 at each start of the game. That also reads the list of the Mac's cameras and
// makes each one an instance in the registry's category of video inputs, with its name and the value VfmPort. While a
// program streams, the filter is connected to that port on 127.0.0.1 (vfm-camera.c) and reads pictures: width and
// height as little-endian 16-bit numbers, then rows of BGR from the top.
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

enum { WIDTH = 400, HEIGHT = 300, FPS = 15, TYPES = 2, PINS = 2 };
enum { LIST_PORT = 4109, FIRST_CAMERA_PORT = 4110, MAX_CAMERAS = 10, LABEL_BYTES = 32 };
static const REFERENCE_TIME FRAME = 10000000 / FPS;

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

static void fill_type(AM_MEDIA_TYPE *type, VIDEOINFOHEADER *info, int index) {
    int bits = index == 0 ? 32 : 24;
    memset(type, 0, sizeof(*type));
    memset(info, 0, sizeof(*info));
    info->bmiHeader.biSize = sizeof(info->bmiHeader);
    info->bmiHeader.biWidth = WIDTH;
    info->bmiHeader.biHeight = HEIGHT;
    info->bmiHeader.biPlanes = 1;
    info->bmiHeader.biBitCount = (WORD)bits;
    info->bmiHeader.biCompression = BI_RGB;
    info->bmiHeader.biSizeImage = WIDTH * HEIGHT * bits / 8;
    info->AvgTimePerFrame = FRAME;
    info->dwBitRate = info->bmiHeader.biSizeImage * 8 * FPS;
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
    if (bitmap->biWidth != WIDTH || abs(bitmap->biHeight) != HEIGHT || bitmap->biCompression != BI_RGB) return -1;
    if (IsEqualGUID(&type->subtype, &MEDIASUBTYPE_RGB32) && bitmap->biBitCount == 32) return 0;
    if (IsEqualGUID(&type->subtype, &MEDIASUBTYPE_RGB24) && bitmap->biBitCount == 24) return 1;
    return -1;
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
    }
    return true;
}

static SOCKET connect_port(USHORT port) {
    SOCKET link = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // Short, so that Stop never waits long.
    DWORD timeout = 1000;
    if (link == INVALID_SOCKET) return link;
    setsockopt(link, SOL_SOCKET, SO_RCVTIMEO, (char *)&timeout, sizeof(timeout));
    if (connect(link, (struct sockaddr *)&address, sizeof(address)) == 0) return link;
    closesocket(link);
    return INVALID_SOCKET;
}

// Write the picture, scaled to the fixed size, in the rows' order that the connection asks for.
static void draw(BYTE *out, const AM_MEDIA_TYPE *type, const BYTE *picture, unsigned width, unsigned height) {
    const BITMAPINFOHEADER *bitmap = &((VIDEOINFOHEADER *)type->pbFormat)->bmiHeader;
    unsigned bytes = bitmap->biBitCount / 8, stride = (WIDTH * bytes + 3) & ~3u;
    for (unsigned y = 0; y < HEIGHT; y++) {
        BYTE *to = out + stride * (bitmap->biHeight > 0 ? HEIGHT - 1 - y : y);
        const BYTE *row = picture + (size_t)(y * height / HEIGHT) * width * 3;
        for (unsigned x = 0; x < WIDTH; x++, to += bytes) {
            const BYTE *from = row + x * width / WIDTH * 3;
            to[0] = from[0];
            to[1] = from[1];
            to[2] = from[2];
            if (bytes == 4) to[3] = 255;
        }
    }
}

static void deliver(struct filter *filter, const BYTE *picture, unsigned width, unsigned height) {
    REFERENCE_TIME time = 0, end;
    EnterCriticalSection(&filter->lock);
    bool running = filter->state == State_Running;
    if (filter->clock) IReferenceClock_GetTime(filter->clock, &time);
    time -= filter->start;
    LeaveCriticalSection(&filter->lock);
    // A camera has no pictures while it is paused.
    if (!running) return;
    if (time < 0) time = 0;
    end = time + FRAME;
    // Connections do not change while the thread runs, so the pins need no lock.
    for (int i = 0; i < PINS; i++) {
        struct pin *pin = &filter->pins[i];
        IMediaSample *sample;
        BYTE *data;
        if (!pin->input || IMemAllocator_GetBuffer(pin->allocator, &sample, NULL, NULL, 0) != S_OK) continue;
        if (SUCCEEDED(IMediaSample_GetPointer(sample, &data)) && IMediaSample_GetSize(sample) >= (long)pin->type.lSampleSize) {
            draw(data, &pin->type, picture, width, height);
            IMediaSample_SetActualDataLength(sample, (long)pin->type.lSampleSize);
            IMediaSample_SetTime(sample, &time, &end);
            IMediaSample_SetSyncPoint(sample, TRUE);
            IMemInputPin_Receive(pin->input, sample);
        }
        IMediaSample_Release(sample);
    }
}

static DWORD WINAPI stream(void *data) {
    struct filter *filter = data;
    BYTE *picture = calloc(WIDTH * HEIGHT, 3);
    SOCKET link = INVALID_SOCKET;
    WSADATA wsa;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    WSAStartup(MAKEWORD(2, 2), &wsa);
    while (picture && WaitForSingleObject(filter->stop, 0) == WAIT_TIMEOUT) {
        BYTE header[4];
        if (link == INVALID_SOCKET) link = connect_port(filter->port);
        if (link != INVALID_SOCKET && receive_all(link, header, sizeof(header))) {
            unsigned width = header[0] | header[1] << 8, height = header[2] | header[3] << 8;
            if (width && height && width <= WIDTH && height <= HEIGHT &&
                receive_all(link, picture, (int)(width * height * 3))) {
                deliver(filter, picture, width, height);
                continue;
            }
        }
        // No camera, or it stopped: black, and another try in a second.
        if (link != INVALID_SOCKET) closesocket(link);
        link = INVALID_SOCKET;
        memset(picture, 0, WIDTH * HEIGHT * 3);
        deliver(filter, picture, WIDTH, HEIGHT);
        WaitForSingleObject(filter->stop, 1000);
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

struct type_enum { IEnumMediaTypes IEnumMediaTypes_iface; LONG refs; ULONG at; struct pin *pin; };
struct pin_enum { IEnumPins IEnumPins_iface; LONG refs; ULONG at; struct filter *filter; };
static HRESULT new_type_enum(struct pin *pin, ULONG at, IEnumMediaTypes **out);
static HRESULT new_pin_enum(struct filter *filter, ULONG at, IEnumPins **out);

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
            // Take the whole type if it was given, with its rows' order.
            const AM_MEDIA_TYPE *use = wanted && offered(wanted) == i ? wanted : &type;
            if (FAILED(hr = IPin_ReceiveConnection(peer, iface, use))) continue;
            clear_type(&pin->type);
            hr = copy_type(&pin->type, use);
            pin->type.lSampleSize = info.bmiHeader.biSizeImage;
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
static HRESULT WINAPI pin_QueryAccept(IPin *iface, const AM_MEDIA_TYPE *type) { (void)iface; return offered(type) >= 0 ? S_OK : S_FALSE; }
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
    else { clear_type(&pin->type); hr = copy_type(&pin->type, type); pin->type_set = SUCCEEDED(hr); }
    LeaveCriticalSection(&pin->filter->lock);
    return hr;
}
static HRESULT WINAPI config_GetFormat(IAMStreamConfig *iface, AM_MEDIA_TYPE **out) {
    struct pin *pin = from_config(iface);
    HRESULT hr = S_OK;
    EnterCriticalSection(&pin->filter->lock);
    if (pin->peer || pin->type_set) {
        *out = CoTaskMemAlloc(sizeof(**out));
        if (*out && FAILED(copy_type(*out, &pin->type))) { CoTaskMemFree(*out); *out = NULL; }
    } else *out = new_type(0);
    if (!*out) hr = E_OUTOFMEMORY;
    LeaveCriticalSection(&pin->filter->lock);
    return hr;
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
        const SIZE size = {WIDTH, HEIGHT};
        VIDEO_STREAM_CONFIG_CAPS caps = {.guid = FORMAT_VideoInfo, .InputSize = size, .MinCroppingSize = size, .MaxCroppingSize = size,
            .CropGranularityX = 1, .CropGranularityY = 1, .CropAlignX = 1, .CropAlignY = 1, .MinOutputSize = size, .MaxOutputSize = size,
            .OutputGranularityX = 1, .OutputGranularityY = 1, .MinFrameInterval = FRAME, .MaxFrameInterval = FRAME,
            .MinBitsPerSecond = WIDTH * HEIGHT * 24 * FPS, .MaxBitsPerSecond = WIDTH * HEIGHT * 32 * FPS};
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
static HRESULT WINAPI types_Next(IEnumMediaTypes *iface, ULONG count, AM_MEDIA_TYPE **out, ULONG *got) {
    struct type_enum *types = from_types(iface);
    ULONG n = 0;
    while (n < count && types->at < TYPES && (out[n] = new_type((int)types->at))) { n++; types->at++; }
    if (got) *got = n;
    return n == count ? S_OK : S_FALSE;
}
static HRESULT WINAPI types_Skip(IEnumMediaTypes *iface, ULONG count) {
    struct type_enum *types = from_types(iface);
    types->at = count > TYPES - types->at ? TYPES + 0u : types->at + count;
    return types->at < TYPES ? S_OK : S_FALSE;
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
    EnterCriticalSection(&filter->lock);
    filter->state = State_Stopped;
    LeaveCriticalSection(&filter->lock);
    // Without the lock, which the thread may be waiting for.
    stop_stream(filter);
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
    BYTE head[10];
    int count = 0;
    SOCKET link = connect_port(LIST_PORT);
    if (link == INVALID_SOCKET) return 0;
    if (receive_all(link, head, sizeof(head)) && !memcmp(head, "VFC\2", 4) && head[4] <= MAX_CAMERAS && head[5] == FPS &&
        (head[6] | head[7] << 8) == WIDTH && (head[8] | head[9] << 8) == HEIGHT &&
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
    for (int i = 0; i < 2 && !count; i++) { Sleep(1000); count = read_list(labels); }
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
