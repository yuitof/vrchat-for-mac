// SPDX-License-Identifier: MIT
// Windows probe for the cameras a game sees through Wine: opens each camera's preview as RGB32 through the DirectShow
// capture graph, as VRChat does, and counts the pictures. With a size, it sets that one on the camera first.
//   camera-probe.exe [SECONDS [NAME_PART [WIDTHxHEIGHT@FPS]]]
//   x86_64-w64-mingw32-gcc -std=gnu11 -O2 -Wall -Wextra -s camera-probe.c -o camera-probe.exe -lstrmiids -luuid -lole32 -loleaut32
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <initguid.h>
#include <dshow.h>
#include <qedit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

DEFINE_GUID(CLSID_NullRenderer, 0xc1f400a4, 0x3f08, 0x11d3, 0x9f, 0x0b, 0x00, 0x60, 0x08, 0x03, 0x9e, 0x37);

static volatile LONG frames, changed;
static double first_time = -1, last_time;
static unsigned last_sum;
static BYTE corner[4], middle[4];

static HRESULT WINAPI cb_QueryInterface(ISampleGrabberCB *iface, REFIID iid, void **out) { (void)iid; *out = iface; return S_OK; }
static ULONG WINAPI cb_AddRef(ISampleGrabberCB *iface) { (void)iface; return 2; }
static ULONG WINAPI cb_Release(ISampleGrabberCB *iface) { (void)iface; return 1; }
static HRESULT WINAPI cb_SampleCB(ISampleGrabberCB *iface, double time, IMediaSample *sample) { (void)iface; (void)time; (void)sample; return S_OK; }
static HRESULT WINAPI cb_BufferCB(ISampleGrabberCB *iface, double time, BYTE *data, LONG size) {
    unsigned sum = 0;
    (void)iface;
    for (LONG i = 0; i < size; i += 4) sum = sum * 31 + data[i] + data[i + 1] * 256u + data[i + 2] * 65536u;
    if (first_time < 0) first_time = time;
    last_time = time;
    if (frames && sum != last_sum) InterlockedIncrement(&changed);
    last_sum = sum;
    memcpy(corner, data, 4);
    memcpy(middle, data + size / 8 * 4, 4);
    InterlockedIncrement(&frames);
    return S_OK;
}
static ISampleGrabberCBVtbl cb_vtbl = {cb_QueryInterface, cb_AddRef, cb_Release, cb_SampleCB, cb_BufferCB};
static ISampleGrabberCB callback = {&cb_vtbl};

#define CHECK(what, call) do { HRESULT hr = (call); if (FAILED(hr)) { printf("  %s: 0x%08lx\n", what, (unsigned long)hr); return; } } while (0)

// Choose the offered RGB32 type of a size, with a rate, as programs do.
static HRESULT choose(ICaptureGraphBuilder2 *builder, IBaseFilter *camera, long width, long height, long fps) {
    IAMStreamConfig *config;
    int count = 0, size = 0;
    HRESULT hr = ICaptureGraphBuilder2_FindInterface(builder, &PIN_CATEGORY_PREVIEW, &MEDIATYPE_Video, camera, &IID_IAMStreamConfig, (void **)&config);
    if (FAILED(hr)) return hr;
    hr = VFW_E_TYPE_NOT_ACCEPTED;
    IAMStreamConfig_GetNumberOfCapabilities(config, &count, &size);
    for (int i = 0; i < count && hr != S_OK; i++) {
        AM_MEDIA_TYPE *offer;
        BYTE caps[256];
        if (IAMStreamConfig_GetStreamCaps(config, i, &offer, caps) != S_OK) continue;
        VIDEOINFOHEADER *info = (VIDEOINFOHEADER *)offer->pbFormat;
        if (info->bmiHeader.biWidth != width || info->bmiHeader.biHeight != height || info->bmiHeader.biBitCount != 32) continue;
        info->AvgTimePerFrame = 10000000 / fps;
        hr = IAMStreamConfig_SetFormat(config, offer);
    }
    IAMStreamConfig_Release(config);
    return hr;
}

static void open_camera(IMoniker *moniker, double seconds, const char *wanted) {
    IGraphBuilder *graph;
    ICaptureGraphBuilder2 *builder;
    IBaseFilter *camera, *grabber_filter, *renderer;
    ISampleGrabber *grabber;
    IMediaControl *control;
    IAMStreamConfig *config;
    AM_MEDIA_TYPE type = {.majortype = MEDIATYPE_Video, .subtype = MEDIASUBTYPE_RGB32, .formattype = FORMAT_VideoInfo};
    CHECK("open", IMoniker_BindToObject(moniker, NULL, NULL, &IID_IBaseFilter, (void **)&camera));
    CoCreateInstance(&CLSID_FilterGraph, NULL, CLSCTX_INPROC_SERVER, &IID_IGraphBuilder, (void **)&graph);
    CoCreateInstance(&CLSID_CaptureGraphBuilder2, NULL, CLSCTX_INPROC_SERVER, &IID_ICaptureGraphBuilder2, (void **)&builder);
    CoCreateInstance(&CLSID_SampleGrabber, NULL, CLSCTX_INPROC_SERVER, &IID_IBaseFilter, (void **)&grabber_filter);
    CoCreateInstance(&CLSID_NullRenderer, NULL, CLSCTX_INPROC_SERVER, &IID_IBaseFilter, (void **)&renderer);
    IBaseFilter_QueryInterface(grabber_filter, &IID_ISampleGrabber, (void **)&grabber);
    ICaptureGraphBuilder2_SetFiltergraph(builder, graph);
    IGraphBuilder_AddFilter(graph, camera, L"Camera");
    IGraphBuilder_AddFilter(graph, grabber_filter, L"Grabber");
    IGraphBuilder_AddFilter(graph, renderer, L"Renderer");
    HRESULT found = ICaptureGraphBuilder2_FindInterface(builder, &PIN_CATEGORY_CAPTURE, &MEDIATYPE_Video, camera, &IID_IAMStreamConfig, (void **)&config);
    if (SUCCEEDED(found)) {
        int count = 0, size = 0;
        IAMStreamConfig_GetNumberOfCapabilities(config, &count, &size);
        for (int i = 0; i < count; i++) {
            AM_MEDIA_TYPE *offer;
            BYTE caps[256];
            if (IAMStreamConfig_GetStreamCaps(config, i, &offer, caps) != S_OK) continue;
            const VIDEOINFOHEADER *info = (VIDEOINFOHEADER *)offer->pbFormat;
            printf("  offers %ldx%ld, %d bits, %.1f fps\n", info->bmiHeader.biWidth, info->bmiHeader.biHeight, info->bmiHeader.biBitCount,
                   info->AvgTimePerFrame ? 1e7 / (double)info->AvgTimePerFrame : 0);
        }
    } else printf("  no stream configuration: 0x%08lx\n", (unsigned long)found);
    long width, height, fps;
    if (wanted && sscanf(wanted, "%ldx%ld@%ld", &width, &height, &fps) == 3 && fps > 0)
        CHECK("choose the size", choose(builder, camera, width, height, fps));
    ISampleGrabber_SetMediaType(grabber, &type);
    ISampleGrabber_SetBufferSamples(grabber, FALSE);
    ISampleGrabber_SetCallback(grabber, &callback, 1);
    CHECK("connect the preview as RGB32", ICaptureGraphBuilder2_RenderStream(builder, &PIN_CATEGORY_PREVIEW, &MEDIATYPE_Video, (IUnknown *)camera, grabber_filter, renderer));
    AM_MEDIA_TYPE connected;
    if (ISampleGrabber_GetConnectedMediaType(grabber, &connected) == S_OK && connected.pbFormat) {
        const VIDEOINFOHEADER *info = (VIDEOINFOHEADER *)connected.pbFormat;
        printf("  connected as %ldx%ld, %.1f fps\n", info->bmiHeader.biWidth, info->bmiHeader.biHeight,
               info->AvgTimePerFrame ? 1e7 / (double)info->AvgTimePerFrame : 0);
        CoTaskMemFree(connected.pbFormat);
    }
    IGraphBuilder_QueryInterface(graph, &IID_IMediaControl, (void **)&control);
    for (int turn = 0; turn < 2; turn++) {
        frames = changed = 0;
        first_time = -1;
        DWORD start = GetTickCount();
        CHECK("run", IMediaControl_Run(control));
        Sleep((DWORD)(seconds * 1000));
        DWORD stopping = GetTickCount();
        IMediaControl_Stop(control);
        printf("  %ld pictures in %.1f s, %ld of them new, timestamps %.2f to %.2f s, corner %d,%d,%d middle %d,%d,%d, stopped in %lu ms\n", frames,
               (stopping - start) / 1000.0, changed, first_time, last_time, corner[2], corner[1], corner[0], middle[2], middle[1], middle[0],
               GetTickCount() - stopping);
    }
    IMediaControl_Release(control);
    ISampleGrabber_SetCallback(grabber, NULL, 1);
    if (SUCCEEDED(found)) IAMStreamConfig_Release(config);
    ISampleGrabber_Release(grabber);
    ICaptureGraphBuilder2_Release(builder);
    ULONG graph_refs = IGraphBuilder_Release(graph);
    IBaseFilter_Release(renderer);
    IBaseFilter_Release(grabber_filter);
    ULONG refs = IBaseFilter_Release(camera);
    printf("  released, references left: graph %lu, camera %lu\n", graph_refs, refs);
}

int main(int argc, char **argv) {
    double seconds = argc > 1 ? atof(argv[1]) : 5;
    ICreateDevEnum *devices;
    IEnumMoniker *all;
    IMoniker *moniker;
    setvbuf(stdout, NULL, _IONBF, 0);
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    CoCreateInstance(&CLSID_SystemDeviceEnum, NULL, CLSCTX_INPROC_SERVER, &IID_ICreateDevEnum, (void **)&devices);
    if (ICreateDevEnum_CreateClassEnumerator(devices, &CLSID_VideoInputDeviceCategory, &all, 0) != S_OK) { puts("no cameras"); return 0; }
    while (IEnumMoniker_Next(all, 1, &moniker, NULL) == S_OK) {
        IPropertyBag *bag;
        VARIANT name;
        char text[256] = "?";
        VariantInit(&name);
        if (SUCCEEDED(IMoniker_BindToStorage(moniker, NULL, NULL, &IID_IPropertyBag, (void **)&bag))) {
            if (SUCCEEDED(IPropertyBag_Read(bag, L"FriendlyName", &name, NULL)))
                WideCharToMultiByte(CP_UTF8, 0, V_BSTR(&name), -1, text, sizeof(text), NULL, NULL);
            VariantClear(&name);
            IPropertyBag_Release(bag);
        }
        printf("camera \"%s\"\n", text);
        if (seconds > 0 && (argc < 3 || strstr(text, argv[2]))) open_camera(moniker, seconds, argc > 3 ? argv[3] : NULL);
        IMoniker_Release(moniker);
    }
    return 0;
}
