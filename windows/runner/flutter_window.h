#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>

#include "win32_window.h"

// 系统当前是否浅色主题（注册表 AppsUseLightTheme，1=浅色）。
// 别的翻译单元也要用，所以放在头文件里共享。
bool SystemIsLightTheme();

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new Flutter window hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  // 进程内单例：揭幕兜底（splash 超时）要找到磁贴窗口用。
  static FlutterWindow* instance();

  // 揭幕：把磁贴窗口显示出来。
  //
  // 磁贴窗口原本在 Flutter 第一帧就显示，但那时插件才刚开始编译，卡片是空的，
  // 用户会看着它们一张张往外蹦 —— 启动幕布盖的只是屏幕中间一小块，四周的
  // 卡片全露在外面。所以改成等 Dart 报告全部就绪（splashFinish）再显示，
  // 幕布落下时底下已经是完整的桌面。
  void RevealTiles();

  // 把一行日志转给 Dart，由那边统一落进 userdata\logs\。
  //
  // C++ 这边的 printf 在发布版是丢的：GUI 子系统没有控制台，
  // main.cpp 只在有父控制台或调试器时才 attach。日志系统统一收口后，
  // native 也走这条。
  void Log(const std::string& message);

  // 通知 Dart 某个次级窗口已在原生侧隐藏（例如 Alt+F4 / 任务栏关闭）。
  void NotifyWindowHidden(const std::string& key);

  // 检查桌面带 Z 序并同步桌面遮挡可见性（WinEvent 回调与看门狗定时器共用）。
  void CheckDesktopBand(HWND hwnd);

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // 把窗口重新铺满整个虚拟屏。磁贴窗口的不变式，显示器插拔和缩放变化后都要做
  // 一次；[reason] 只是写进日志，用来分辨是哪条消息触发的。
  void CoverVirtualScreen(HWND hwnd, const char* reason);

  // 把 DPI 变化转发给 Flutter 的视图窗口（embedder 的 FLUTTERVIEW）。
  //
  // 磁贴窗口是那个视图窗口的父（SetChildContent 里的 SetParent），
  // 而 Windows 规定 DPI 预告消息由父窗口转发给孩子。embedder 靠这条
  // 消息刷新它内部的 current_dpi_，Flutter 的 devicePixelRatio 才有新值。
  //
  // 不转发的话：Flutter 的 dpr 永远停在旧值 → Dart 侧按旧 dpr 换算卡片
  // 位置 → 算错还存盘固化 → 「一切换显示器卡片就乱飞」。
  void ForwardDpiChangedToFlutterView(HWND hwnd, WPARAM wparam, LPARAM lparam);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Dart 推送命中区矩形的通道。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      method_channel_;

  // 当前是否有任意磁贴部分露出在桌面（未被前台不透明窗口 100% 遮挡）。
  bool desktop_visible_ = true;

  // 监听前景切换（Win+D 等），触发毫秒级桌面带 Z 序核查。
  HWINEVENTHOOK foreground_hook_ = nullptr;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
