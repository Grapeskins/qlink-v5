#ifdef _WIN32

#include "win_drop_target.h"

#include <SDL3/SDL.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>

namespace sidelantern::player {
  namespace {

    constexpr CLSID kClsidDragDropHelper = {
      0x4657278a, 0x411b, 0x11d2, { 0x83, 0x9a, 0x00, 0xc0, 0x4f, 0xd9, 0x18, 0xd0 }
    };
    constexpr IID kIidDropTargetHelper = {
      0x4657278b, 0x411b, 0x11d2, { 0x83, 0x9a, 0x00, 0xc0, 0x4f, 0xd9, 0x18, 0xd0 }
    };

    std::string wide_to_utf8(const std::wstring &wstr) {
      if (wstr.empty()) return {};
      const int len = WideCharToMultiByte(
        CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()), nullptr, 0, nullptr, nullptr
      );
      if (len <= 0) return {};
      std::string out(static_cast<size_t>(len), '\0');
      WideCharToMultiByte(
        CP_UTF8, 0, wstr.data(), static_cast<int>(wstr.size()), out.data(), len, nullptr, nullptr
      );
      return out;
    }

    bool has_hdrop_format(IDataObject *data_obj) {
      if (!data_obj) return false;
      FORMATETC fmt {};
      fmt.cfFormat = CF_HDROP;
      fmt.ptd = nullptr;
      fmt.dwAspect = DVASPECT_CONTENT;
      fmt.lindex = -1;
      fmt.tymed = TYMED_HGLOBAL;
      return data_obj->QueryGetData(&fmt) == S_OK;
    }

    std::vector<std::string> extract_hdrop_paths(IDataObject *data_obj) {
      std::vector<std::string> paths;
      if (!data_obj) return paths;
      FORMATETC fmt {};
      fmt.cfFormat = CF_HDROP;
      fmt.ptd = nullptr;
      fmt.dwAspect = DVASPECT_CONTENT;
      fmt.lindex = -1;
      fmt.tymed = TYMED_HGLOBAL;
      STGMEDIUM stg {};
      if (FAILED(data_obj->GetData(&fmt, &stg))) {
        return paths;
      }
      if (stg.tymed == TYMED_HGLOBAL && stg.hGlobal != nullptr) {
        auto hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
        if (hdrop != nullptr) {
          const UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
          paths.reserve(count);
          for (UINT i = 0; i < count; ++i) {
            const UINT chars = DragQueryFileW(hdrop, i, nullptr, 0);
            if (chars == 0) continue;
            std::wstring buf(chars + 1, L'\0');
            if (DragQueryFileW(hdrop, i, buf.data(), chars + 1) > 0) {
              buf.resize(chars);
              auto utf8 = wide_to_utf8(buf);
              if (!utf8.empty()) {
                paths.push_back(std::move(utf8));
              }
            }
          }
          GlobalUnlock(stg.hGlobal);
        }
      }
      ReleaseStgMedium(&stg);
      return paths;
    }

    class OleDropTargetImpl final : public IDropTarget {
    public:
      OleDropTargetImpl(HWND hwnd, WinDropTarget::DropCallback on_drop, WinDropTarget::HoverCallback on_hover):
          hwnd_(hwnd),
          on_drop_(std::move(on_drop)),
          on_hover_(std::move(on_hover)) {
        const HRESULT helper_hr = CoCreateInstance(
          kClsidDragDropHelper,
          nullptr,
          CLSCTX_INPROC_SERVER,
          kIidDropTargetHelper,
          reinterpret_cast<void **>(&helper_)
        );
        if (FAILED(helper_hr) || !helper_) {
          std::fprintf(stderr, "[drop-target] IDropTargetHelper unavailable: hr=0x%08lx\n", static_cast<unsigned long>(helper_hr));
          std::fflush(stderr);
        }
      }

      ~OleDropTargetImpl() {
        if (helper_) {
          helper_->Release();
          helper_ = nullptr;
        }
      }

      HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == IID_IUnknown || riid == IID_IDropTarget) {
          *ppv = static_cast<IDropTarget *>(this);
          AddRef();
          return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
      }

      ULONG STDMETHODCALLTYPE AddRef() override {
        return static_cast<ULONG>(ref_count_.fetch_add(1, std::memory_order_relaxed) + 1);
      }

      ULONG STDMETHODCALLTYPE Release() override {
        const ULONG remaining = static_cast<ULONG>(ref_count_.fetch_sub(1, std::memory_order_acq_rel) - 1);
        if (remaining == 0) {
          delete this;
        }
        return remaining;
      }

      HRESULT STDMETHODCALLTYPE DragEnter(IDataObject *pDataObj, DWORD /*grfKeyState*/, POINTL pt, DWORD *pdwEffect) override {
        accepting_ = has_hdrop_format(pDataObj);
        if (pdwEffect) {
          *pdwEffect = accepting_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
        }
        if (helper_) {
          POINT p {pt.x, pt.y};
          helper_->DragEnter(hwnd_, pDataObj, &p, pdwEffect ? *pdwEffect : DROPEFFECT_NONE);
        }
        if (accepting_ && on_hover_) {
          on_hover_(true);
        }
        return S_OK;
      }

      HRESULT STDMETHODCALLTYPE DragOver(DWORD /*grfKeyState*/, POINTL pt, DWORD *pdwEffect) override {
        if (pdwEffect) {
          *pdwEffect = accepting_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
        }
        if (helper_) {
          POINT p {pt.x, pt.y};
          helper_->DragOver(&p, pdwEffect ? *pdwEffect : DROPEFFECT_NONE);
        }
        return S_OK;
      }

      HRESULT STDMETHODCALLTYPE DragLeave() override {
        if (helper_) {
          helper_->DragLeave();
        }
        if (accepting_ && on_hover_) {
          on_hover_(false);
        }
        accepting_ = false;
        return S_OK;
      }

      HRESULT STDMETHODCALLTYPE Drop(IDataObject *pDataObj, DWORD /*grfKeyState*/, POINTL pt, DWORD *pdwEffect) override {
        const bool ok = has_hdrop_format(pDataObj);
        if (pdwEffect) {
          *pdwEffect = ok ? DROPEFFECT_COPY : DROPEFFECT_NONE;
        }
        if (helper_) {
          POINT p {pt.x, pt.y};
          helper_->Drop(pDataObj, &p, pdwEffect ? *pdwEffect : DROPEFFECT_NONE);
        }
        accepting_ = false;
        if (!ok) {
          if (on_hover_) on_hover_(false);
          return S_OK;
        }

        auto paths = extract_hdrop_paths(pDataObj);
        if (!paths.empty() && on_drop_) {
          POINT client_pt {pt.x, pt.y};
          ScreenToClient(hwnd_, &client_pt);
          RECT rc {};
          GetClientRect(hwnd_, &rc);
          const double w = static_cast<double>(std::max<LONG>(1, rc.right - rc.left));
          const double h = static_cast<double>(std::max<LONG>(1, rc.bottom - rc.top));
          const double nx = std::clamp(static_cast<double>(client_pt.x) / w, 0.0, 1.0);
          const double ny = std::clamp(static_cast<double>(client_pt.y) / h, 0.0, 1.0);
          on_drop_(paths, nx, ny);
        } else if (on_hover_) {
          on_hover_(false);
        }
        return S_OK;
      }

    private:
      std::atomic<long> ref_count_ {1};
      HWND hwnd_ = nullptr;
      IDropTargetHelper *helper_ = nullptr;
      bool accepting_ = false;
      WinDropTarget::DropCallback on_drop_;
      WinDropTarget::HoverCallback on_hover_;
    };

  }  // namespace

  struct WinDropTarget::Impl {
    HWND hwnd = nullptr;
    OleDropTargetImpl *target = nullptr;
    bool ole_initialized = false;
  };

  WinDropTarget::WinDropTarget() = default;

  WinDropTarget::~WinDropTarget() {
    detach();
  }

  bool WinDropTarget::attach(SDL_Window *window, DropCallback on_drop, HoverCallback on_hover) {
    detach();
    if (!window) return false;
    auto *hwnd = static_cast<HWND>(
      SDL_GetPointerProperty(SDL_GetWindowProperties(window), SDL_PROP_WINDOW_WIN32_HWND_POINTER, nullptr)
    );
    if (!hwnd) return false;

    auto impl = std::make_unique<Impl>();
    impl->hwnd = hwnd;
    const HRESULT ole_hr = OleInitialize(nullptr);
    impl->ole_initialized = SUCCEEDED(ole_hr);
    if (FAILED(ole_hr)) {
      std::fprintf(stderr, "[drop-target] OleInitialize failed: hr=0x%08lx\n", static_cast<unsigned long>(ole_hr));
      std::fflush(stderr);
    }

    // Revoke any pre-existing OLE target (e.g. from SDL3) and disable legacy WM_DROPFILES
    // so RegisterDragDrop receives OLE drag events with native translucent ghost previews.
    RevokeDragDrop(hwnd);
    DragAcceptFiles(hwnd, FALSE);

    impl->target = new OleDropTargetImpl(hwnd, std::move(on_drop), std::move(on_hover));
    const HRESULT reg_hr = RegisterDragDrop(hwnd, impl->target);
    if (FAILED(reg_hr)) {
      std::fprintf(stderr, "[drop-target] RegisterDragDrop failed: hr=0x%08lx\n", static_cast<unsigned long>(reg_hr));
      std::fflush(stderr);
      impl->target->Release();
      impl->target = nullptr;
      if (impl->ole_initialized) {
        OleUninitialize();
      }
      DragAcceptFiles(hwnd, TRUE);
      return false;
    }

    impl_ = std::move(impl);
    return true;
  }

  void WinDropTarget::detach() {
    if (!impl_) return;
    if (impl_->hwnd && impl_->target) {
      RevokeDragDrop(impl_->hwnd);
      impl_->target->Release();
      impl_->target = nullptr;
    }
    if (impl_->ole_initialized) {
      OleUninitialize();
      impl_->ole_initialized = false;
    }
    impl_.reset();
  }

}  // namespace sidelantern::player

#endif
