#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdint.h>
#include <vector>
#include <string> 
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <avrt.h> 
#include <wincrypt.h>

#pragma comment(lib, "avrt.lib")
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "crypt32.lib")

// Ses yakalama için global değişkenler
IMMDeviceEnumerator* pEnumerator = nullptr;
IMMDevice* pDevice = nullptr;
IAudioClient* pAudioClient = nullptr;
IAudioCaptureClient* pCaptureClient = nullptr;
WAVEFORMATEX* pwfx = nullptr;

#define SAFE_RELEASE(p) { if(p) { (p)->Release(); (p)=nullptr; } }

ID3D11Device* device = nullptr;
ID3D11DeviceContext* context = nullptr;
IDXGIOutputDuplication* deskDupl = nullptr;
ID3D11Texture2D* stagingTexture = nullptr;

uint8_t* frameBuffer = nullptr;
int currentBufferSize = 0;
int screenW = 0;
int screenH = 0;

// İleri bildirim
extern "C" __declspec(dllexport) int InitializeCapture();

// --- BASE64 VE AES DEŞİFRELEME ---
std::vector<BYTE> DecodeBase64(const std::string& base64Str) {
    DWORD decodedSize = 0;
    if (!CryptStringToBinaryA(base64Str.c_str(), 0, CRYPT_STRING_BASE64, nullptr, &decodedSize, nullptr, nullptr)) {
        return {};
    }
    std::vector<BYTE> buffer(decodedSize);
    if (!CryptStringToBinaryA(base64Str.c_str(), 0, CRYPT_STRING_BASE64, buffer.data(), &decodedSize, nullptr, nullptr)) {
        return {};
    }
    return buffer;
}

std::string DecryptAES256CBC(const std::vector<BYTE>& encryptedData) {
    if (encryptedData.empty()) return "";

    HCRYPTPROV hProv = 0;
    HCRYPTKEY hKey = 0;
    std::string decryptedText = "";

    const char* secretKey = "SkyDeskRemoteDesktopSecureKey32!";
    const char* ivBlock = "SkyDeskIVBlock16";

    if (CryptAcquireContext(&hProv, nullptr, nullptr, PROV_RSA_AES, CRYPT_VERIFYCONTEXT)) {
        struct AESKeyBlob {
            BLOBHEADER header;
            DWORD keyLength;
            BYTE keyData[32];
        } keyBlob;

        keyBlob.header.bType = PLAINTEXTKEYBLOB;
        keyBlob.header.bVersion = CUR_BLOB_VERSION;
        keyBlob.header.reserved = 0;
        keyBlob.header.aiKeyAlg = CALG_AES_256;
        keyBlob.keyLength = 32;
        memcpy(keyBlob.keyData, secretKey, 32);

        if (CryptImportKey(hProv, reinterpret_cast<BYTE*>(&keyBlob), sizeof(keyBlob), 0, 0, &hKey)) {
            CryptSetKeyParam(hKey, KP_IV, reinterpret_cast<const BYTE*>(ivBlock), 0);

            std::vector<BYTE> cipherBuffer = encryptedData;
            DWORD dataLength = static_cast<DWORD>(cipherBuffer.size());

            if (CryptDecrypt(hKey, 0, TRUE, 0, cipherBuffer.data(), &dataLength)) {
                decryptedText = std::string(reinterpret_cast<char*>(cipherBuffer.data()), dataLength);
            }
            CryptDestroyKey(hKey);
        }
        CryptReleaseContext(hProv, 0);
    }
    return decryptedText;
}

extern "C" {
    double currentScale = 1.0; 

    __declspec(dllexport) void SetQualityScale(double scale) {
        if (scale < 0.1) scale = 0.1;
        if (scale > 1.0) scale = 1.0;
        currentScale = scale;
    }

    // --- SES (AUDIO) FONKSİYONLARI ---
    __declspec(dllexport) int InitializeAudioCapture() {
        CoInitialize(nullptr);
        HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, __uuidof(IMMDeviceEnumerator), (void**)&pEnumerator);
        if (FAILED(hr)) return -1;

        hr = pEnumerator->GetDefaultAudioEndpoint(eRender, eConsole, &pDevice);
        if (FAILED(hr)) return -2;

        hr = pDevice->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, (void**)&pAudioClient);
        if (FAILED(hr)) return -3;

        hr = pAudioClient->GetMixFormat(&pwfx);
        if (FAILED(hr)) return -4;

        hr = pAudioClient->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 0, 0, pwfx, nullptr);
        if (FAILED(hr)) return -5;

        hr = pAudioClient->GetService(__uuidof(IAudioCaptureClient), (void**)&pCaptureClient);
        if (FAILED(hr)) return -6;

        hr = pAudioClient->Start();
        return (SUCCEEDED(hr)) ? 0 : -7;
    }

    __declspec(dllexport) uint8_t* GetAudioFrame(int* outBufferSize, int* outFrames) {
        if (!pCaptureClient) {
            if (outBufferSize) *outBufferSize = 0;
            if (outFrames) *outFrames = 0;
            return nullptr;
        }

        UINT32 packetLength = 0;
        HRESULT hr = pCaptureClient->GetNextPacketSize(&packetLength);

        if (SUCCEEDED(hr) && packetLength > 0) {
            BYTE* pData;
            UINT32 framesAvailable;
            DWORD flags;

            hr = pCaptureClient->GetBuffer(&pData, &framesAvailable, &flags, nullptr, nullptr);
            if (SUCCEEDED(hr)) {
                *outBufferSize = framesAvailable * pwfx->nBlockAlign;
                *outFrames = (int)framesAvailable; 

                if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
                    pCaptureClient->ReleaseBuffer(framesAvailable);
                    *outBufferSize = 0;
                    return nullptr;
                }
                return (uint8_t*)pData;
            }
        }
        *outBufferSize = 0;
        *outFrames = 0;
        return nullptr;
    }

    __declspec(dllexport) void ReleaseAudioBuffer(int frames) {
        if (pCaptureClient && frames > 0) {
            pCaptureClient->ReleaseBuffer((UINT32)frames);
        }
    }

    __declspec(dllexport) void StopAudioCapture() {
        if (pAudioClient) pAudioClient->Stop();
        SAFE_RELEASE(pCaptureClient);
        SAFE_RELEASE(pAudioClient);
        SAFE_RELEASE(pDevice);
        SAFE_RELEASE(pEnumerator);
        if (pwfx) { CoTaskMemFree(pwfx); pwfx = nullptr; }
        CoUninitialize();
    }

    __declspec(dllexport) uint8_t* GetFramePixels(int* width, int* height) {
    if (!deskDupl || !stagingTexture || screenW == 0 || screenH == 0) {
        *width = 0;
        *height = 0;
        return nullptr;
    }

    // ✅ Artık ölçekleme yok — her zaman native çözünürlük
    *width = screenW;
    *height = screenH;

    int requiredSize = screenW * screenH * 4;

    if (!frameBuffer || currentBufferSize < requiredSize) {
        if (frameBuffer) free(frameBuffer);
        frameBuffer = (uint8_t*)malloc(requiredSize);
        memset(frameBuffer, 0, requiredSize);
        currentBufferSize = requiredSize;
    }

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
                // ✅ Basit satır kopyalama — döngü yok, sadece memcpy (RowPitch farkı olabileceği için satır satır)
                uint8_t* src = (uint8_t*)mapped.pData;
                uint8_t* dst = frameBuffer;
                int rowBytes = screenW * 4;
                for (int y = 0; y < screenH; y++) {
                    memcpy(dst + y * rowBytes, src + y * mapped.RowPitch, rowBytes);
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
    // --- KONTROL (INPUT) FONKSİYONLARI ---
    __declspec(dllexport) void MoveMouse(double normX, double normY) {
        INPUT input = { 0 };
        input.type = INPUT_MOUSE;
        input.mi.dx = (long)(normX * 65535.0 + 0.5);
        input.mi.dy = (long)(normY * 65535.0 + 0.5);
        input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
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
        inputs[1].type = INPUT_MOUSE; inputs[1].mi.dwFlags = MOUSEEVENTF_RIGHTUP; // ✅ DÜZELTİLDİ
        SendInput(2, inputs, sizeof(INPUT));
    }

    __declspec(dllexport) void SendKeyPress(int keyId) {
        INPUT inputs[2] = { 0 };
        inputs[0].type = INPUT_KEYBOARD;
        inputs[1].type = INPUT_KEYBOARD;

bool isControlKey = (keyId <= 31) || (keyId >= 33 && keyId <= 47 && keyId != 44) || (keyId >= 91 && keyId <= 96);

        if (isControlKey) {
            inputs[0].ki.wVk = (WORD)keyId;
            inputs[0].ki.dwFlags = 0; 
            inputs[1].ki.wVk = (WORD)keyId;
            inputs[1].ki.dwFlags = KEYEVENTF_KEYUP;
        } 
        else {
            inputs[0].ki.wVk = 0;
            inputs[0].ki.wScan = (WORD)keyId;
            inputs[0].ki.dwFlags = KEYEVENTF_UNICODE;
            inputs[1].ki.wVk = 0;
            inputs[1].ki.wScan = (WORD)keyId;
            inputs[1].ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        }
        SendInput(2, inputs, sizeof(INPUT));
    }

    __declspec(dllexport) void MouseScroll(int delta) {
        INPUT input = { 0 }; 
        input.type = INPUT_MOUSE; 
        input.mi.dwFlags = MOUSEEVENTF_WHEEL;
        input.mi.mouseData = (DWORD)delta;
        SendInput(1, &input, sizeof(INPUT));
    }

    // --- PANO (CLIPBOARD) FONKSİYONLARI ---
    __declspec(dllexport) void SetClipboardText(const char* encryptedBase64Text) {
        if (!encryptedBase64Text || strlen(encryptedBase64Text) == 0) return;

        std::vector<BYTE> cipherBytes = DecodeBase64(encryptedBase64Text);
        if (cipherBytes.empty()) return;

        std::string plainText = DecryptAES256CBC(cipherBytes);
        if (plainText.empty()) return;

        if (!OpenClipboard(nullptr)) return;
        EmptyClipboard();

        size_t len = plainText.length() + 1;
        HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, len);
        if (hMem) {
            memcpy(GlobalLock(hMem), plainText.c_str(), len);
            GlobalUnlock(hMem);
            SetClipboardData(CF_TEXT, hMem);
        }
        CloseClipboard();
    }

    __declspec(dllexport) const char* GetClipboardText() {
        if (!OpenClipboard(nullptr)) return "";
        
        HANDLE hData = GetClipboardData(CF_TEXT);
        if (hData) {
            char* pszText = static_cast<char*>(GlobalLock(hData));
            static std::string lastClipboard;
            if (pszText) lastClipboard = pszText;
            GlobalUnlock(hData);
            CloseClipboard();
            return lastClipboard.c_str();
        }
        
        CloseClipboard();
        return "";
    }

    __declspec(dllexport) int InitializeCapture() {
        if (deskDupl != nullptr && stagingTexture != nullptr && screenW > 0) {
            return 0; 
        }

        SAFE_RELEASE(stagingTexture);
        SAFE_RELEASE(deskDupl);
        SAFE_RELEASE(context);
        SAFE_RELEASE(device);

        UINT createDeviceFlags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;

        D3D_FEATURE_LEVEL featureLevels[] = {
            D3D_FEATURE_LEVEL_11_1,
            D3D_FEATURE_LEVEL_11_0,
            D3D_FEATURE_LEVEL_10_1,
            D3D_FEATURE_LEVEL_10_0
        };
        D3D_FEATURE_LEVEL featureLevel;

        HRESULT hr = D3D11CreateDevice(
            nullptr, 
            D3D_DRIVER_TYPE_HARDWARE, 
            nullptr, 
            createDeviceFlags, 
            featureLevels, 
            ARRAYSIZE(featureLevels), 
            D3D11_SDK_VERSION, 
            &device, 
            &featureLevel, 
            &context
        );
        
        if (FAILED(hr)) return -1;

        IDXGIDevice* dxgiDevice = nullptr;
        device->QueryInterface(__uuidof(IDXGIDevice), (void**)&dxgiDevice);
        
        IDXGIAdapter* dxgiAdapter = nullptr;
        dxgiDevice->GetParent(__uuidof(IDXGIAdapter), (void**)&dxgiAdapter);
        
        IDXGIOutput* dxgiOutput = nullptr;
        dxgiAdapter->EnumOutputs(0, &dxgiOutput);
        
        IDXGIOutput1* dxgiOutput1 = nullptr;
        dxgiOutput->QueryInterface(__uuidof(IDXGIOutput1), (void**)&dxgiOutput1);
        
        hr = dxgiOutput1->DuplicateOutput(device, &deskDupl);
        
        SAFE_RELEASE(dxgiOutput1);
        SAFE_RELEASE(dxgiOutput);
        SAFE_RELEASE(dxgiAdapter);
        SAFE_RELEASE(dxgiDevice);

        if (FAILED(hr)) return -2; 

        DXGI_OUTDUPL_DESC desc;
        deskDupl->GetDesc(&desc);
        screenW = desc.ModeDesc.Width;
        screenH = desc.ModeDesc.Height;

        int requiredSize = screenW * screenH * 4;
        if (!frameBuffer || currentBufferSize < requiredSize) {
            if (frameBuffer) free(frameBuffer);
            frameBuffer = (uint8_t*)malloc(requiredSize);
            memset(frameBuffer, 0, requiredSize); 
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
        
        return (SUCCEEDED(hr)) ? 0 : -3;
    }
}