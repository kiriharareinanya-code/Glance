"""部署到本机正式安装目录并启动（自证用）。

用法：
  python tool/deploy_dev.py                 # 直接部署现有 Release 产物并启动
  python tool/deploy_dev.py --no-launch     # 仅部署不启动
  python tool/deploy_dev.py --build         # 先增量编译 Release（跳过图标摇树与 pub）再部署
  python tool/deploy_dev.py --build --debug # 极速 Debug 增量编译并部署（跳过 AOT gen_snapshot）

按项目约定：
  - 覆盖前必须先 taskkill，否则占用中的 exe/dll 覆盖会失败；
  - 启动**必须**用 explorer.exe，不能用 subprocess.Popen ——
    Popen 起的进程留在本命令的 Job 里，脚本一退出 Job 关闭，
    程序被连带强杀，且现场零痕迹（曾因此被折腾一个多小时）。
"""

import argparse
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNNER_BUILD = ROOT / "build" / "windows" / "x64" / "runner"
DST = Path.home() / "Glance"
EXE = "glance.exe"

# **绝不能覆盖**的目录：用户数据。
#
# `build/.../Release/` 下如果残留一份 `userdata/`（以前直接从编译产物目录
# 启动过程序就会有，而且 `flutter build` 不会清它），上面那个"整个目录
# copytree"会把这**几周前的旧 config.json 覆盖到用户的正式安装里**——
# 表现就是"每次重新编译部署后，设置/布局都退回某个旧样子"。
#
# 用户的设置只属于 DST 那一份，编译产物里的是历史副本，永远不该参与部署。
SKIP = {"userdata"}


def find_flutter() -> str:
    found = shutil.which("flutter") or shutil.which("flutter.bat")
    if found:
        return found
    fallback = Path(r"C:\src\flutter\bin\flutter.bat")
    if fallback.exists():
        return str(fallback)
    sys.exit("未找到 flutter 可执行文件，请将其加入 PATH 或安装到 C:\\src\\flutter")


def build(debug: bool) -> None:
    flutter = find_flutter()
    cmd = [flutter, "build", "windows", "--debug" if debug else "--release"]
    if not debug:
        cmd.append("--no-tree-shake-icons")
    cmd.append("--no-pub")

    mode_name = "Debug (JIT)" if debug else "Release (AOT)"
    print(f"[build] 开始增量编译 {mode_name}：{' '.join(cmd)}")
    t0 = time.perf_counter()
    res = subprocess.run(cmd, cwd=ROOT)
    elapsed = time.perf_counter() - t0
    if res.returncode != 0:
        sys.exit(res.returncode)
    print(f"[build] 完成，耗时 {elapsed:.1f}s")


def kill() -> None:
    subprocess.run(["taskkill", "/F", "/IM", EXE], capture_output=True)
    # 等进程真正退干净，否则文件还被占着
    subprocess.run(
        ["timeout", "/T", "2", "/NOBREAK"],
        capture_output=True,
        shell=True,
    )


def deploy(debug: bool) -> None:
    t0 = time.perf_counter()
    src = RUNNER_BUILD / ("Debug" if debug else "Release")
    kill()
    if not src.exists():
        sys.exit(f"编译产物不存在：{src}")

    if debug:
        # 从 Release 切到 Debug 时清除残留 AOT app.so，避免模式混用
        (DST / "data" / "app.so").unlink(missing_ok=True)
    else:
        (DST / "data" / "flutter_assets" / "kernel_blob.bin").unlink(
            missing_ok=True
        )

    skipped = []
    for p in src.iterdir():
        if p.name in SKIP:
            skipped.append(p.name)
            continue
        if p.is_dir():
            shutil.copytree(p, DST / p.name, dirs_exist_ok=True)
        else:
            shutil.copy2(p, DST / p.name)
    elapsed = time.perf_counter() - t0
    print(f"[deploy] 已部署 {src} -> {DST}（耗时 {elapsed:.1f}s）")
    if skipped:
        print(f"（已跳过用户数据：{', '.join(skipped)}）")


def launch() -> None:
    # 必须 explorer.exe：见模块 docstring。
    subprocess.run(["explorer.exe", str(DST / EXE)], capture_output=True)
    print("已通过 explorer.exe 启动")


def main() -> None:
    parser = argparse.ArgumentParser(description="构建、部署并启动 Glance")
    parser.add_argument(
        "--build",
        action="store_true",
        help="部署前先执行增量编译（不强制清理 exe）",
    )
    parser.add_argument(
        "--debug",
        action="store_true",
        help="使用 Debug 模式（配合 --build 可跳过 AOT 编译以获得最快开发反馈）",
    )
    parser.add_argument(
        "--no-launch",
        action="store_true",
        help="仅部署覆盖目标目录，不自动启动 glance.exe",
    )
    args = parser.parse_args()

    if args.build:
        build(args.debug)
    deploy(args.debug)
    if not args.no_launch:
        launch()


if __name__ == "__main__":
    main()
