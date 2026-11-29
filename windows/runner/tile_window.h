// 每张桌面磁贴对应的独立原生小窗（单引擎多视图）。
//
// 所有磁贴原本画在同一个覆盖全虚拟屏的透明窗口里，任何一张卡片动画
// 都会触发整屏透明帧缓冲重合成。拆成每张卡一个紧贴尺寸的 TileWindow 后，
// 仅重绘的那张卡片提交自己的小表面，静止卡片零重绘、零合成开销。
#ifndef RUNNER_TILE_WINDOW_H_
#define RUNNER_TILE_WINDOW_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

class TileWindow {
 public:
  // 是否以置顶方式创建（仅 --raise 截图调试用，正常恒为 false，常驻 Z 序最底）。
  static void SetTopmostMode(bool topmost);

  // 为 card_id 获取或复用一个 TileWindow，并设置物理像素边界与圆角。
  // 返回对应的 Flutter viewId；失败返回 -1。
  static int64_t Acquire(const std::string& card_id,
                         int64_t engine_id,
                         int x,
                         int y,
                         int w,
                         int h,
                         int radius);

  // 更新已激活卡片窗口的物理像素边界与圆角。
  static void UpdateBounds(const std::string& card_id,
                           int x,
                           int y,
                           int w,
                           int h,
                           int radius);

  // 释放卡片窗口：隐藏并放入空闲池等待下次复用，不销毁 FlutterView。
  static void Release(const std::string& card_id);

  // 揭幕时一次性显示所有已激活的卡片窗口。
  static void RevealAll();

  // Win+D 显示桌面看门狗：若桌面带跑到了任意激活磁贴上方，将磁贴抬回其正上方。
  static bool KeepAllAboveDesktopBand();

  // 当前所有已激活卡片的屏幕物理矩形（供遮挡检测使用）。
  static std::vector<RECT> ActiveScreenRects();

  // 是否存在已激活的卡片窗口。
  static bool HasActiveWindows();

 private:
  TileWindow() = default;

  bool Create(int64_t engine_id, int x, int y, int w, int h, int radius);
  void SetBounds(int x, int y, int w, int h, int radius);
  void ShowNoActivate();
  void Hide();

  static void EnsureWindowClass(HINSTANCE hinst);
  static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM w, LPARAM l);
  LRESULT Handle(HWND hwnd, UINT msg, WPARAM w, LPARAM l);

  HWND hwnd_ = nullptr;
  HWND child_ = nullptr;
  void* controller_ = nullptr;  // FlutterDesktopViewControllerRef
  int64_t view_id_ = -1;

  int last_x_ = 0;
  int last_y_ = 0;
  int last_w_ = 0;
  int last_h_ = 0;

  static bool topmost_;
  static bool revealed_;
  static bool lifting_above_band_;
};

#endif  // RUNNER_TILE_WINDOW_H_
