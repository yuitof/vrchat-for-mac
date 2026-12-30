// SPDX-License-Identifier: MIT
// Windows probe for the audio a game sees through Wine: lists the WASAPI devices, then plays and records on the
// chosen ones, and reports pace, gaps and latency.
//   audio-probe.exe [SECONDS [OUTPUT_INDEX INPUT_INDEX [tone]]]     index -1 is the default device
// It plays silence, or with "tone" a 440 Hz tone. That is for an output that is looped back to the input in the
// guest: the recording then tells of each lost or repeated sample, and of the delay from writing to reading.
//   x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -s audio-probe.c -o audio-probe.exe -lole32 -luuid
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <functiondiscoverykeys_devpkey.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

static double now(void) {
    LARGE_INTEGER t, f;
    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return (double)t.QuadPart / (double)f.QuadPart;
}

static void name_of(IMMDevice *device, char *out, int size) {
    IPropertyStore *store;
    PROPVARIANT value;
    strcpy(out, "?");
    if (FAILED(IMMDevice_OpenPropertyStore(device, STGM_READ, &store))) return;
    PropVariantInit(&value);
    if (SUCCEEDED(IPropertyStore_GetValue(store, &PKEY_Device_FriendlyName, &value)) && value.vt == VT_LPWSTR)
        WideCharToMultiByte(CP_UTF8, 0, value.pwszVal, -1, out, size, NULL, NULL);
    PropVariantClear(&value);
    IPropertyStore_Release(store);
}

static void list(IMMDeviceEnumerator *devices, EDataFlow flow) {
    IMMDeviceCollection *all;
    IMMDevice *device;
    UINT count = 0;
    char name[256];
    if (SUCCEEDED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(devices, flow, eConsole, &device))) {
        name_of(device, name, sizeof(name));
        IMMDevice_Release(device);
    } else strcpy(name, "none");
    if (FAILED(IMMDeviceEnumerator_EnumAudioEndpoints(devices, flow, DEVICE_STATE_ACTIVE, &all))) return;
    IMMDeviceCollection_GetCount(all, &count);
    printf("%s: %u, default \"%s\"\n", flow == eRender ? "outputs" : "inputs", count, name);
    for (UINT i = 0; i < count; i++) {
        IMMDeviceCollection_Item(all, i, &device);
        name_of(device, name, sizeof(name));
        printf("  %u \"%s\"\n", i, name);
        IMMDevice_Release(device);
    }
    IMMDeviceCollection_Release(all);
}

static const double STEP = 2 * 3.14159265358979323846 * 440 / 48000;
static volatile double tone_written;

struct run { bool tone; IMMDeviceEnumerator *devices; EDataFlow flow; int index; double seconds; };

static DWORD WINAPI stream(void *data) {
    struct run *run = data;
    const char *what = run->flow == eRender ? "play" : "record";
    IMMDevice *device = NULL;
    IMMDeviceCollection *all;
    IAudioClient *client = NULL;
    IAudioRenderClient *render = NULL;
    IAudioCaptureClient *capture = NULL;
    WAVEFORMATEX *format;
    REFERENCE_TIME latency = 0, period = 0;
    UINT32 size = 0;
    HRESULT hr;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (run->index < 0) IMMDeviceEnumerator_GetDefaultAudioEndpoint(run->devices, run->flow, eConsole, &device);
    else if (SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(run->devices, run->flow, DEVICE_STATE_ACTIVE, &all)))
        IMMDeviceCollection_Item(all, run->index, &device);
    if (!device) { printf("%s: no device\n", what); return 1; }
    if (FAILED(hr = IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_ALL, NULL, (void **)&client)) ||
        FAILED(hr = IAudioClient_GetMixFormat(client, &format)) ||
        FAILED(hr = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK,
                                            400000, 0, format, NULL))) {
        printf("%s: could not open, 0x%08lx\n", what, (unsigned long)hr);
        return 1;
    }
    HANDLE event = CreateEventW(NULL, FALSE, FALSE, NULL);
    IAudioClient_SetEventHandle(client, event);
    IAudioClient_GetBufferSize(client, &size);
    IAudioClient_GetStreamLatency(client, &latency);
    IAudioClient_GetDevicePeriod(client, &period, NULL);
    printf("%s: %lu Hz, %u channels, buffer %.1f ms, period %.1f ms, latency %.1f ms\n", what, format->nSamplesPerSec,
           format->nChannels, size * 1000.0 / format->nSamplesPerSec, period / 1e4, latency / 1e4);
    BYTE *bytes;
    if (run->flow == eRender) {
        IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render);
        if (SUCCEEDED(IAudioRenderClient_GetBuffer(render, size, &bytes)))
            IAudioRenderClient_ReleaseBuffer(render, size, AUDCLNT_BUFFERFLAGS_SILENT);
    } else IAudioClient_GetService(client, &IID_IAudioCaptureClient, (void **)&capture);
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    IAudioClient_Start(client);
    double start = now(), last = start, longest = 0, first = 0;
    UINT64 frames = run->flow == eRender ? size : 0, expected = 0, phase = 0, heard = 0;
    double before = 0, last_sample = 0, round_trip = 0, worst = 0;
    unsigned breaks = 0, quiet = 0;
    unsigned events = 0, late = 0, empty = 0, packets = 0, loud = 0, gaps = 0, timeouts = 0;
    while (now() - start < run->seconds) {
        if (WaitForSingleObject(event, 500) != WAIT_OBJECT_0) { timeouts++; continue; }
        double t = now();
        if (events++ && t - last > longest) longest = t - last;
        if (events > 1 && t - last > 0.03) late++;
        last = t;
        if (render) {
            UINT32 padding = 0;
            IAudioClient_GetCurrentPadding(client, &padding);
            if (!padding) empty++;
            if (size > padding && SUCCEEDED(IAudioRenderClient_GetBuffer(render, size - padding, &bytes))) {
                bool sound = run->tone && t - start > 1;
                for (UINT32 i = 0; sound && i < size - padding; i++, phase++)
                    for (int c = 0; c < format->nChannels; c++)
                        ((float *)bytes)[i * format->nChannels + c] = 0.25f * (float)cos(STEP * (double)phase);
                if (sound && !tone_written) tone_written = now();
                IAudioRenderClient_ReleaseBuffer(render, size - padding, sound ? 0 : AUDCLNT_BUFFERFLAGS_SILENT);
                frames += size - padding;
            }
        } else {
            UINT32 got, next;
            DWORD flags;
            UINT64 position;
            while (SUCCEEDED(IAudioCaptureClient_GetNextPacketSize(capture, &next)) && next &&
                   IAudioCaptureClient_GetBuffer(capture, &bytes, &got, &flags, &position, NULL) == S_OK) {
                if (!first) first = t - start;
                if (packets++ && ((flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) || position != expected)) gaps++;
                expected = position + got;
                for (UINT32 i = 0; i < got * format->nBlockAlign; i++)
                    if (bytes[i] && !(flags & AUDCLNT_BUFFERFLAGS_SILENT)) { loud++; break; }
                // A tone's samples follow from the two before them, so a break in it is not one.
                for (UINT32 i = 0; run->tone && i < got; i++) {
                    double sample = flags & AUDCLNT_BUFFERFLAGS_SILENT ? 0 : ((float *)bytes)[i * format->nChannels];
                    if (!heard) {
                        if (fabs(sample) > 0.05) { heard = 1; round_trip = now() - tone_written; }
                    } else if (++heard > 48000 / 2) {
                        double error = fabs(sample - (2 * cos(STEP) * last_sample - before));
                        if (error > 0.002) { breaks++; if (error > worst) worst = error; }
                        if (fabs(sample) < 1e-6 && fabs(last_sample) < 1e-6) quiet++;
                    }
                    before = last_sample;
                    last_sample = sample;
                }
                frames += got;
                IAudioCaptureClient_ReleaseBuffer(capture, got);
            }
        }
    }
    double took = now() - start;
    IAudioClient_Stop(client);
    printf("%s: %.2f s of sound in %.2f s, %u wake-ups, %u later than 30 ms, longest %.0f ms, %u without a wake-up in 500 ms", what,
           (double)frames / format->nSamplesPerSec, took, events, late, longest * 1e3, timeouts);
    if (render) printf(", ran dry %u times\n", empty);
    else printf(", first after %.0f ms, %u packets, %u with sound, %u gaps\n", first * 1e3, packets, loud, gaps);
    if (capture && run->tone) {
        if (heard) printf("tone: %.1f s heard, delay %.0f ms, %u samples out of line (worst %.3f), %.1f ms of silence\n",
                          (double)heard / format->nSamplesPerSec, round_trip * 1e3, breaks, worst, quiet / 48.0);
        else puts("tone: not heard");
    }
    fflush(stdout);
    return 0;
}

int main(int argc, char **argv) {
    IMMDeviceEnumerator *devices;
    setvbuf(stdout, NULL, _IONBF, 0);
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL, &IID_IMMDeviceEnumerator, (void **)&devices))) {
        puts("no device enumerator");
        return 1;
    }
    list(devices, eRender);
    list(devices, eCapture);
    double seconds = argc > 1 ? atof(argv[1]) : 0;
    if (seconds <= 0) return 0;
    bool tone = argc > 4 && !strcmp(argv[4], "tone");
    struct run play = {tone, devices, eRender, argc > 2 ? atoi(argv[2]) : -1, seconds};
    struct run record = {tone, devices, eCapture, argc > 3 ? atoi(argv[3]) : -1, seconds};
    HANDLE threads[2] = {CreateThread(NULL, 0, stream, &play, 0, NULL), CreateThread(NULL, 0, stream, &record, 0, NULL)};
    WaitForMultipleObjects(2, threads, TRUE, INFINITE);
    return 0;
}
