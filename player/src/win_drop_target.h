#pragma once

#ifdef _WIN32

#include <functional>
#include <memory>
#include <string>
#include <vector>

struct SDL_Window;

namespace sidelantern::player {

  /**
   * @brief Native Win32 OLE IDropTarget + IDropTargetHelper bridge for SDL3 windows.
   *
   * Renders Windows Explorer's native translucent file/folder drag ghost over the
   * stream window and reports normalized client drop coordinates (0.0..1.0).
   */
  class WinDropTarget {
  public:
    using DropCallback = std::function<void(const std::vector<std::string> &paths, double nx, double ny)>;
    using HoverCallback = std::function<void(bool active)>;

    WinDropTarget();
    ~WinDropTarget();
    WinDropTarget(const WinDropTarget &) = delete;
    WinDropTarget &operator=(const WinDropTarget &) = delete;

    bool attach(SDL_Window *window, DropCallback on_drop, HoverCallback on_hover);
    void detach();

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
  };

}  // namespace sidelantern::player

#endif
