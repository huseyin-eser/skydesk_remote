#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <mmreg.h>
#include <mmsystem.h>
#include <stdint.h>
#include <algorithm>
#include <string>
#include <vector>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "winmm.lib")

#define SAFE_RELEASE(p) { if(p) { (p)->Release(); (p)=nullptr; } }

// ---------------------------------------------------------------------------
// Ekran yakalama durumu
// ---------------------------------------------------------------------------
static ID3D11Device* device = nullptr;
static ID3D11DeviceContext* context = nullptr;
static IDXGIOutputDuplication* deskDupl = nullptr;
static ID3D11Texture2D* stagingTexture = nullptr;

static uint8_t* frameBuffer = nullptr;
static int currentBufferSize = 0;
static int screenW = 0;
static int screenH = 0;

// Yakalanan monitörün sanal masaüstündeki konumu (çoklu monitör için)
static RECT outputRect = { 0, 0, 0, 0 };

// ---------------------------------------------------------------------------
// Ses yakalama (sistem sesi, WASAPI loopback) durumu
// ---------------------------------------------------------------------------
static IMMDeviceEnumerator* pEnumerator = nullptr;
static IMMDevice* pDevice = nullptr;
static IAudioClient* pAudioClient = nullptr;
static IAudioCaptureClient* pCaptureClient = nullptr;
static WAVEFORMATEX* pwfx = nullptr;
static bool audioComInitialized = false;

enum class SampleKind { Unsupported, Float32, Pcm16, Pcm24, Pcm32 };
static SampleKind captureKind = SampleKind::Unsupported;
static int captureChannels = 0;
static int outChannels = 0;
static std::vector<int16_t> audioOut;

// ---------------------------------------------------------------------------
// Ses çalma (alıcı tarafı, waveOut) durumu
// ---------------------------------------------------------------------------
struct PlayBuffer {
    WAVEHDR hdr;
    std::vector<char> data;
    bool prepared;
};
static const int kPlayBufferCount = 48;
static HWAVEOUT hWaveOut = nullptr;
static PlayBuffer playBuffers[kPlayBufferCount] = {};
static int playSampleRate = 0;
static int playChannels = 0;

extern "C" {

// ===========================================================================
// EKRAN
// ===========================================================================
__declspec(dllexport) void SetQualityScale(double scale) {
    // Ölçekleme Dart tarafında (encoder isolate) yapılıyor; uyumluluk için tutuluyor.
    (void)scale;
}

__declspec(dllexport) int InitializeCapture() {
    if (deskDupl != nullptr && stagingTexture != nullptr && screenW > 0) {
        return 0;
    }

    SAFE_RELEASE(stagingTexture);
    SAFE_RELEASE(deskDupl);
    SAFE_RELEASE(context);
    SAFE_RELEASE(device);

    D3D_FEATURE_LEVEL featureLevels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
        D3D_FEATURE_LEVEL_10_0
    };
    D3D_FEATURE_LEVEL featureLevel;

    HRESULT hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                   D3D11_CREATE_DEVICE_BGRA_SUPPORT, featureLevels,
                                   ARRAYSIZE(featureLevels), D3D11_SDK_VERSION,
                                   &device, &featureLevel, &context);
    if (FAILED(hr) || !device || !context) return -1;

    IDXGIDevice* dxgiDevice = nullptr;
    IDXGIAdapter* dxgiAdapter = nullptr;
    IDXGIOutput* dxgiOutput = nullptr;
    IDXGIOutput1* dxgiOutput1 = nullptr;

    hr = device->QueryInterface(__uuidof(IDXGIDevice), (void**)&dxgiDevice);
    if (SUCCEEDED(hr)) hr = dxgiDevice->GetParent(__uuidof(IDXGIAdapter), (void**)&dxgiAdapter);
    if (SUCCEEDED(hr)) hr = dxgiAdapter->EnumOutputs(0, &dxgiOutput);
    if (SUCCEEDED(hr)) {
        DXGI_OUTPUT_DESC outDesc;
        if (SUCCEEDED(dxgiOutput->GetDesc(&outDesc))) {
            outputRect = outDesc.DesktopCoordinates;
        }
        hr = dxgiOutput->QueryInterface(__uuidof(IDXGIOutput1), (void**)&dxgiOutput1);
    }
    if (SUCCEEDED(hr)) hr = dxgiOutput1->DuplicateOutput(device, &deskDupl);

    SAFE_RELEASE(dxgiOutput1);
    SAFE_RELEASE(dxgiOutput);
    SAFE_RELEASE(dxgiAdapter);
    SAFE_RELEASE(dxgiDevice);

    if (FAILED(hr) || !deskDupl) return -2;

    DXGI_OUTDUPL_DESC desc;
    deskDupl->GetDesc(&desc);
    screenW = desc.ModeDesc.Width;
    screenH = desc.ModeDesc.Height;

    int requiredSize = screenW * screenH * 4;
    if (!frameBuffer || currentBufferSize < requiredSize) {
        free(frameBuffer);
        frameBuffer = (uint8_t*)calloc(requiredSize, 1);
        if (!frameBuffer) {
            currentBufferSize = 0;
            return -4;
        }
        currentBufferSize = requiredSize;
    }

    D3D11_TEXTURE2D_DESC texDesc = { 0 };
    texDesc.Width = screenW;
    texDesc.Height = screenH;
    texDesc.MipLevels = 1;
    texDesc.ArraySize = 1;
    texDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    texDesc.SampleDesc.Count = 1;
    texDesc.Usage = D3D11_USAGE_STAGING;
    texDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

    hr = device->CreateTexture2D(&texDesc, nullptr, &stagingTexture);
    return SUCCEEDED(hr) ? 0 : -3;
}

__declspec(dllexport) uint8_t* GetFramePixels(int* width, int* height) {
    if (!deskDupl || !stagingTexture || !frameBuffer || screenW == 0 || screenH == 0) {
        *width = 0;
        *height = 0;
        return nullptr;
    }

    *width = screenW;
    *height = screenH;

    DXGI_OUTDUPL_FRAME_INFO frameInfo;
    IDXGIResource* desktopRes = nullptr;
    HRESULT hr = deskDupl->AcquireNextFrame(10, &frameInfo, &desktopRes);

    if (hr == DXGI_ERROR_ACCESS_LOST) {
        SAFE_RELEASE(stagingTexture);
        SAFE_RELEASE(deskDupl);
        *width = 0;
        *height = 0;
        return nullptr;
    }

    if (SUCCEEDED(hr) && desktopRes) {
        ID3D11Texture2D* gpuTexture = nullptr;
        desktopRes->QueryInterface(__uuidof(ID3D11Texture2D), (void**)&gpuTexture);
        if (gpuTexture) {
            context->CopyResource(stagingTexture, gpuTexture);
            D3D11_MAPPED_SUBRESOURCE mapped;
            if (SUCCEEDED(context->Map(stagingTexture, 0, D3D11_MAP_READ, 0, &mapped))) {
                uint8_t* src = (uint8_t*)mapped.pData;
                int rowBytes = screenW * 4;
                for (int y = 0; y < screenH; y++) {
                    memcpy(frameBuffer + y * rowBytes, src + y * mapped.RowPitch, rowBytes);
                }
                context->Unmap(stagingTexture, 0);
            }
            SAFE_RELEASE(gpuTexture);
        }
        SAFE_RELEASE(desktopRes);
        deskDupl->ReleaseFrame();
    }

    return frameBuffer;
}

// ===========================================================================
// FARE
// ===========================================================================

// normX/normY: yakalanan monitör içindeki 0..1 konum.
__declspec(dllexport) void MoveMouse(double normX, double normY) {
    if (normX < 0) normX = 0;
    if (normX > 1) normX = 1;
    if (normY < 0) normY = 0;
    if (normY > 1) normY = 1;

    INPUT input = { 0 };
    input.type = INPUT_MOUSE;

    int outW = outputRect.right - outputRect.left;
    int outH = outputRect.bottom - outputRect.top;
    int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);

    if (outW > 0 && outH > 0 && vw > 1 && vh > 1) {
        // Monitör içi konumu sanal masaüstü koordinatına çevir
        double px = outputRect.left + normX * (outW - 1);
        double py = outputRect.top + normY * (outH - 1);
        input.mi.dx = (LONG)((px - vx) * 65535.0 / (vw - 1) + 0.5);
        input.mi.dy = (LONG)((py - vy) * 65535.0 / (vh - 1) + 0.5);
        input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    } else {
        // Yakalama başlamadıysa birincil monitörü kullan
        input.mi.dx = (LONG)(normX * 65535.0 + 0.5);
        input.mi.dy = (LONG)(normY * 65535.0 + 0.5);
        input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE;
    }
    SendInput(1, &input, sizeof(INPUT));
}

__declspec(dllexport) void LeftClick() {
    INPUT inputs[2] = { 0 };
    inputs[0].type = INPUT_MOUSE; inputs[0].mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
    inputs[1].type = INPUT_MOUSE; inputs[1].mi.dwFlags = MOUSEEVENTF_LEFTUP;
    SendInput(2, inputs, sizeof(INPUT));
}

__declspec(dllexport) void LeftMouseDown() {
    INPUT input = { 0 }; input.type = INPUT_MOUSE; input.mi.dwFlags = MOUSEEVENTF_LEFTDOWN;
    SendInput(1, &input, sizeof(INPUT));
}

__declspec(dllexport) void LeftMouseUp() {
    INPUT input = { 0 }; input.type = INPUT_MOUSE; input.mi.dwFlags = MOUSEEVENTF_LEFTUP;
    SendInput(1, &input, sizeof(INPUT));
}

__declspec(dllexport) void RightClick() {
    INPUT inputs[2] = { 0 };
    inputs[0].type = INPUT_MOUSE; inputs[0].mi.dwFlags = MOUSEEVENTF_RIGHTDOWN;
    inputs[1].type = INPUT_MOUSE; inputs[1].mi.dwFlags = MOUSEEVENTF_RIGHTUP;
    SendInput(2, inputs, sizeof(INPUT));
}

__declspec(dllexport) void MouseScroll(int delta) {
    INPUT input = { 0 };
    input.type = INPUT_MOUSE;
    input.mi.dwFlags = MOUSEEVENTF_WHEEL;
    input.mi.mouseData = (DWORD)delta;
    SendInput(1, &input, sizeof(INPUT));
}

// ===========================================================================
// KLAVYE
// ===========================================================================
static const int MOD_FLAG_CTRL = 1;
static const int MOD_FLAG_SHIFT = 2;
static const int MOD_FLAG_ALT = 4;
static const int MOD_FLAG_WIN = 8;

static bool IsExtendedKey(WORD vk) {
    switch (vk) {
        case VK_LEFT: case VK_RIGHT: case VK_UP: case VK_DOWN:
        case VK_HOME: case VK_END: case VK_PRIOR: case VK_NEXT:
        case VK_INSERT: case VK_DELETE:
        case VK_LWIN: case VK_RWIN: case VK_APPS:
            return true;
        default:
            return false;
    }
}

static INPUT MakeVkInput(WORD vk, bool up) {
    INPUT in = { 0 };
    in.type = INPUT_KEYBOARD;
    in.ki.wVk = vk;
    in.ki.wScan = (WORD)MapVirtualKeyW(vk, MAPVK_VK_TO_VSC);
    in.ki.dwFlags = (up ? KEYEVENTF_KEYUP : 0) | (IsExtendedKey(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
    return in;
}

// vk: Windows sanal tuş kodu. modifiers: CTRL=1, SHIFT=2, ALT=4, WIN=8.
__declspec(dllexport) void SendKey(int vk, int modifiers) {
    if (vk <= 0 || vk > 0xFE) return;

    WORD mods[4];
    int modCount = 0;
    if (modifiers & MOD_FLAG_CTRL) mods[modCount++] = VK_CONTROL;
    if (modifiers & MOD_FLAG_SHIFT) mods[modCount++] = VK_SHIFT;
    if (modifiers & MOD_FLAG_ALT) mods[modCount++] = VK_MENU;
    if (modifiers & MOD_FLAG_WIN) mods[modCount++] = VK_LWIN;

    INPUT inputs[10];
    int n = 0;
    for (int i = 0; i < modCount; i++) inputs[n++] = MakeVkInput(mods[i], false);
    inputs[n++] = MakeVkInput((WORD)vk, false);
    inputs[n++] = MakeVkInput((WORD)vk, true);
    for (int i = modCount - 1; i >= 0; i--) inputs[n++] = MakeVkInput(mods[i], true);

    SendInput(n, inputs, sizeof(INPUT));
}

// Bir Unicode karakteri (BMP dışı karakterler dahil) yazdırır.
__declspec(dllexport) void SendUnicodeChar(int codePoint) {
    if (codePoint <= 0 || codePoint > 0x10FFFF) return;
    if (codePoint >= 0xD800 && codePoint <= 0xDFFF) return;

    WCHAR units[2];
    int unitCount = 0;
    if (codePoint > 0xFFFF) {
        int v = codePoint - 0x10000;
        units[unitCount++] = (WCHAR)(0xD800 + (v >> 10));
        units[unitCount++] = (WCHAR)(0xDC00 + (v & 0x3FF));
    } else {
        units[unitCount++] = (WCHAR)codePoint;
    }

    INPUT inputs[4] = {};
    int n = 0;
    for (int i = 0; i < unitCount; i++) {
        inputs[n].type = INPUT_KEYBOARD;
        inputs[n].ki.wScan = units[i];
        inputs[n].ki.dwFlags = KEYEVENTF_UNICODE;
        n++;
        inputs[n].type = INPUT_KEYBOARD;
        inputs[n].ki.wScan = units[i];
        inputs[n].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        n++;
    }
    SendInput(n, inputs, sizeof(INPUT));
}

// ===========================================================================
// PANO
// ===========================================================================
__declspec(dllexport) void SetClipboardText(const char* utf8Text) {
    if (!utf8Text) return;

    int wideLen = MultiByteToWideChar(CP_UTF8, 0, utf8Text, -1, nullptr, 0);
    if (wideLen <= 0) return;

    if (!OpenClipboard(nullptr)) return;
    EmptyClipboard();

    HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, wideLen * sizeof(WCHAR));
    if (hMem) {
        WCHAR* dst = static_cast<WCHAR*>(GlobalLock(hMem));
        if (dst) {
            MultiByteToWideChar(CP_UTF8, 0, utf8Text, -1, dst, wideLen);
            GlobalUnlock(hMem);
            if (!SetClipboardData(CF_UNICODETEXT, hMem)) GlobalFree(hMem);
        } else {
            GlobalFree(hMem);
        }
    }
    CloseClipboard();
}

// ===========================================================================
// SES YAKALAMA (yayıncı)
// ===========================================================================
__declspec(dllexport) void StopAudioCapture() {
    if (pAudioClient) pAudioClient->Stop();
    SAFE_RELEASE(pCaptureClient);
    SAFE_RELEASE(pAudioClient);
    SAFE_RELEASE(pDevice);
    SAFE_RELEASE(pEnumerator);
    if (pwfx) { CoTaskMemFree(pwfx); pwfx = nullptr; }
    captureKind = SampleKind::Unsupported;
    captureChannels = 0;
    outChannels = 0;
    if (audioComInitialized) {
        CoUninitialize();
        audioComInitialized = false;
    }
}

static SampleKind DetectSampleKind(const WAVEFORMATEX* fmt) {
    WORD tag = fmt->wFormatTag;
    if (tag == WAVE_FORMAT_EXTENSIBLE && fmt->cbSize >= 22) {
        const WAVEFORMATEXTENSIBLE* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(fmt);
        // KSDATAFORMAT_SUBTYPE_* GUID'lerinin ilk alanı format etiketidir
        tag = (WORD)ext->SubFormat.Data1;
    }
    if (tag == WAVE_FORMAT_IEEE_FLOAT && fmt->wBitsPerSample == 32) return SampleKind::Float32;
    if (tag == WAVE_FORMAT_PCM) {
        if (fmt->wBitsPerSample == 16) return SampleKind::Pcm16;
        if (fmt->wBitsPerSample == 24) return SampleKind::Pcm24;
        if (fmt->wBitsPerSample == 32) return SampleKind::Pcm32;
    }
    return SampleKind::Unsupported;
}

__declspec(dllexport) int InitializeAudioCapture() {
    if (pCaptureClient) return 0; // zaten açık

    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    audioComInitialized = SUCCEEDED(hr); // S_OK veya S_FALSE: karşılığında CoUninitialize gerekir

    hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                          __uuidof(IMMDeviceEnumerator), (void**)&pEnumerator);
    if (FAILED(hr)) { StopAudioCapture(); return -1; }

    hr = pEnumerator->GetDefaultAudioEndpoint(eRender, eConsole, &pDevice);
    if (FAILED(hr)) { StopAudioCapture(); return -2; }

    hr = pDevice->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, (void**)&pAudioClient);
    if (FAILED(hr)) { StopAudioCapture(); return -3; }

    hr = pAudioClient->GetMixFormat(&pwfx);
    if (FAILED(hr)) { StopAudioCapture(); return -4; }

    captureKind = DetectSampleKind(pwfx);
    if (captureKind == SampleKind::Unsupported) { StopAudioCapture(); return -8; }
    captureChannels = pwfx->nChannels;
    outChannels = captureChannels >= 2 ? 2 : 1;

    // 200 ms tampon (100 ns birimi)
    hr = pAudioClient->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK,
                                  2000000, 0, pwfx, nullptr);
    if (FAILED(hr)) { StopAudioCapture(); return -5; }

    hr = pAudioClient->GetService(__uuidof(IAudioCaptureClient), (void**)&pCaptureClient);
    if (FAILED(hr)) { StopAudioCapture(); return -6; }

    hr = pAudioClient->Start();
    if (FAILED(hr)) { StopAudioCapture(); return -7; }
    return 0;
}

static inline int16_t ConvertSample(const BYTE* p) {
    switch (captureKind) {
        case SampleKind::Float32: {
            float f;
            memcpy(&f, p, 4);
            if (f > 1.0f) f = 1.0f;
            if (f < -1.0f) f = -1.0f;
            return (int16_t)(f * 32767.0f);
        }
        case SampleKind::Pcm16: {
            int16_t s;
            memcpy(&s, p, 2);
            return s;
        }
        case SampleKind::Pcm24:
            return (int16_t)((p[2] << 8) | p[1]);
        case SampleKind::Pcm32: {
            int32_t s;
            memcpy(&s, p, 4);
            return (int16_t)(s >> 16);
        }
        default:
            return 0;
    }
}

// Bekleyen tüm ses paketlerini okur ve 16-bit PCM (en çok 2 kanal) olarak döndürür.
// Dönen işaretçi bir sonraki çağrıya kadar geçerlidir.
__declspec(dllexport) int16_t* ReadAudioPcm16(int* outBytes, int* outSampleRate, int* outChannelCount) {
    *outBytes = 0;
    *outSampleRate = pwfx ? (int)pwfx->nSamplesPerSec : 0;
    *outChannelCount = outChannels;
    if (!pCaptureClient || !pwfx) return nullptr;

    audioOut.clear();
    const int bytesPerSample = pwfx->wBitsPerSample / 8;
    const int blockAlign = pwfx->nBlockAlign;

    UINT32 packetLength = 0;
    while (SUCCEEDED(pCaptureClient->GetNextPacketSize(&packetLength)) && packetLength > 0) {
        BYTE* pData = nullptr;
        UINT32 frames = 0;
        DWORD flags = 0;
        if (FAILED(pCaptureClient->GetBuffer(&pData, &frames, &flags, nullptr, nullptr))) break;

        size_t base = audioOut.size();
        audioOut.resize(base + (size_t)frames * outChannels);
        if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
            std::fill(audioOut.begin() + base, audioOut.end(), (int16_t)0);
        } else {
            for (UINT32 f = 0; f < frames; f++) {
                const BYTE* frame = pData + (size_t)f * blockAlign;
                for (int c = 0; c < outChannels; c++) {
                    audioOut[base + (size_t)f * outChannels + c] = ConvertSample(frame + c * bytesPerSample);
                }
            }
        }
        pCaptureClient->ReleaseBuffer(frames);

        // Bir seferde en fazla ~1 saniye
        if (audioOut.size() > (size_t)pwfx->nSamplesPerSec * outChannels) break;
    }

    *outBytes = (int)(audioOut.size() * sizeof(int16_t));
    return audioOut.empty() ? nullptr : audioOut.data();
}

// ===========================================================================
// SES ÇALMA (alıcı)
// ===========================================================================
__declspec(dllexport) void StopAudioPlayback() {
    if (!hWaveOut) return;
    waveOutReset(hWaveOut);
    for (int i = 0; i < kPlayBufferCount; i++) {
        if (playBuffers[i].prepared) {
            waveOutUnprepareHeader(hWaveOut, &playBuffers[i].hdr, sizeof(WAVEHDR));
            playBuffers[i].prepared = false;
        }
    }
    waveOutClose(hWaveOut);
    hWaveOut = nullptr;
    playSampleRate = 0;
    playChannels = 0;
}

// 16-bit PCM veriyi çalma kuyruğuna ekler. 0: eklendi, 1: gecikmeyi sınırlamak için atlandı, <0: hata.
__declspec(dllexport) int PlayAudioPcm16(const int16_t* data, int bytes, int sampleRate, int channels) {
    if (!data || bytes <= 0 || sampleRate <= 0 || (channels != 1 && channels != 2)) return -1;

    if (hWaveOut && (sampleRate != playSampleRate || channels != playChannels)) {
        StopAudioPlayback();
    }

    if (!hWaveOut) {
        WAVEFORMATEX wfx = { 0 };
        wfx.wFormatTag = WAVE_FORMAT_PCM;
        wfx.nChannels = (WORD)channels;
        wfx.nSamplesPerSec = (DWORD)sampleRate;
        wfx.wBitsPerSample = 16;
        wfx.nBlockAlign = (WORD)(channels * 2);
        wfx.nAvgBytesPerSec = wfx.nSamplesPerSec * wfx.nBlockAlign;
        if (waveOutOpen(&hWaveOut, WAVE_MAPPER, &wfx, 0, 0, CALLBACK_NULL) != MMSYSERR_NOERROR) {
            hWaveOut = nullptr;
            return -2;
        }
        playSampleRate = sampleRate;
        playChannels = channels;
    }

    // Biten tamponları serbest bırak, kuyruktaki veri miktarını hesapla
    size_t queuedBytes = 0;
    int freeSlot = -1;
    for (int i = 0; i < kPlayBufferCount; i++) {
        PlayBuffer& b = playBuffers[i];
        if (b.prepared && (b.hdr.dwFlags & WHDR_DONE)) {
            waveOutUnprepareHeader(hWaveOut, &b.hdr, sizeof(WAVEHDR));
            b.prepared = false;
        }
        if (b.prepared) {
            queuedBytes += b.hdr.dwBufferLength;
        } else if (freeSlot == -1) {
            freeSlot = i;
        }
    }

    // En fazla ~300 ms gecikme
    const size_t maxQueued = (size_t)sampleRate * channels * 2 * 3 / 10;
    if (freeSlot == -1 || queuedBytes + (size_t)bytes > maxQueued) return 1;

    PlayBuffer& b = playBuffers[freeSlot];
    b.data.assign(reinterpret_cast<const char*>(data), reinterpret_cast<const char*>(data) + bytes);
    ZeroMemory(&b.hdr, sizeof(WAVEHDR));
    b.hdr.lpData = b.data.data();
    b.hdr.dwBufferLength = (DWORD)bytes;
    if (waveOutPrepareHeader(hWaveOut, &b.hdr, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) return -3;
    b.prepared = true;
    if (waveOutWrite(hWaveOut, &b.hdr, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
        waveOutUnprepareHeader(hWaveOut, &b.hdr, sizeof(WAVEHDR));
        b.prepared = false;
        return -4;
    }
    return 0;
}

}  // extern "C"
