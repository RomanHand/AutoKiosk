#!/usr/bin/python3
"""Chromium launcher for kiosk mode.

Replaces the old pywebview (WebKit2GTK) launcher. Opens one or several
URLs in separate Chromium windows, tiling them across the chosen screen.

Every window is started with its own ``--user-data-dir`` under
``PROFILE_BASE``. That marker allows the web panel (main.py) to find and
kill all browser processes later: Chromium daemonizes and forks, so
killing direct children of the panel process does not work.
"""

import argparse
import os
import shutil
import subprocess
import sys
from datetime import datetime

from screeninfo import get_monitors

PROFILE_BASE = "/tmp/autokiosk-profile"
EXTENSION_DIR = "/usr/local/share/autokiosk/extension"
CHROMIUM_LOG = "/tmp/chromium.log"
CHROMIUM_CANDIDATES = ("chromium", "chromium-browser", "google-chrome")

# Kiosk flags taken from the kiosk deployment (deploy_kiosk.sh).
# --kiosk-printing is intentionally dropped: no printer in this build.
KIOSK_FLAGS = [
    "--no-first-run",
    "--noerrdialogs",
    "--disable-features=Translate,TranslateUI",
    "--disable-save-password-bubble",
    "--disable-infobars",
    "--overscroll-history-navigation=0",
    "--no-default-browser-check",
    "--disable-session-crashed-bubble",
    "--disable-pinch",
    "--enable-logging=stderr",
    "--log-level=0",
]


def log(message):
    """Append a line to the Chromium launcher log."""
    timestamp = datetime.now().strftime("%F %T")
    with open(CHROMIUM_LOG, "a", encoding="utf-8") as log_file:
        log_file.write(f"{timestamp} | {message}\n")


def find_chromium():
    """Return the path to the first available Chromium binary."""
    for name in CHROMIUM_CANDIDATES:
        path = shutil.which(name)
        if path:
            return path
    sys.exit(f"Chromium not found (tried: {', '.join(CHROMIUM_CANDIDATES)})")


def get_screen_resolution(n_screen):
    """Return (width, height, x, y) of the given screen."""
    screen_info = get_monitors()[n_screen]
    return screen_info.width, screen_info.height, screen_info.x, screen_info.y


def build_proxy_args(proxy_server, bypass_list, pac_url):
    """Translate proxy settings into Chromium command line arguments."""
    if pac_url:
        return [f"--proxy-pac-url={pac_url}"]
    if proxy_server:
        args = [f"--proxy-server={proxy_server}"]
        if bypass_list:
            args.append(f"--proxy-bypass-list={bypass_list}")
        return args
    return []


def build_command(binary, window, proxy_args):
    """Build the Chromium command line for a single kiosk window.

    ``window`` is a dict with keys: url, x, y, width, height, fullscreen
    and profile_dir.
    """
    cmd = [binary, f"--user-data-dir={window['profile_dir']}"]
    # Explicit geometry is required: the kiosk session has no window
    # manager, so --kiosk/--start-fullscreen alone cannot fullscreen the
    # window (EWMH hints have nobody to honor them). With a WM the
    # geometry is simply overridden by fullscreen state.
    cmd += [f"--window-position={window['x']},{window['y']}",
            f"--window-size={window['width']},{window['height']}"]
    if window['fullscreen']:
        # Single URL: kiosk fullscreen on top of the explicit geometry.
        cmd.append("--kiosk")
    cmd.append(f"--app={window['url']}")
    cmd += KIOSK_FLAGS
    if os.path.isdir(EXTENSION_DIR):
        cmd.append(f"--load-extension={EXTENSION_DIR}")
    cmd += proxy_args
    return cmd


def launch_window(binary, window, proxy_args):
    """Launch a single Chromium kiosk window and log its command line."""
    cmd = build_command(binary, window, proxy_args)
    log(f"LAUNCH geometry={window['width']}x{window['height']}"
        f"+{window['x']}+{window['y']} fullscreen={window['fullscreen']} cmd={cmd}")
    with open(CHROMIUM_LOG, "a", encoding="utf-8") as log_file:
        # Chromium inherits the log fd, so its stderr keeps flowing into
        # the file even after this launcher exits. The process must not
        # be waited for: it is the kiosk browser itself.
        subprocess.Popen(cmd, stdout=log_file,  # pylint: disable=consider-using-with
                         stderr=subprocess.STDOUT,
                         start_new_session=True)


def collect_urls(args):
    """Collect URLs from --url / --urls arguments."""
    urls = [args.url] if args.url else (args.urls or [])
    if not urls:
        sys.exit("use --url <site> or --urls <site1> <site2> ...")
    return urls


def main():
    """Parse arguments and launch kiosk Chromium windows."""
    parser = argparse.ArgumentParser(
        description="Open one or several URLs in kiosk-mode Chromium windows.")
    parser.add_argument('--url', metavar='str', type=str, help='site url')
    parser.add_argument('--urls', metavar='str', nargs='+', help='list of site urls')
    parser.add_argument('--screen', metavar='int', type=int, help='screen number', default=0)
    parser.add_argument('--proxy-server', metavar='str', type=str,
                        help='proxy server, e.g. http://proxy.lan:3128 or socks5://proxy:1080')
    parser.add_argument('--proxy-bypass-list', metavar='str', type=str,
                        help='comma-separated hosts that bypass the proxy')
    parser.add_argument('--proxy-pac-url', metavar='str', type=str,
                        help='PAC script url, overrides --proxy-server')
    args = parser.parse_args()

    urls = collect_urls(args)
    binary = find_chromium()
    proxy_args = build_proxy_args(args.proxy_server, args.proxy_bypass_list,
                                  args.proxy_pac_url)
    width, height, x_offset, y_offset = get_screen_resolution(args.screen)
    tile_width = width // len(urls)

    log(f"START binary={binary} urls={urls} screen={args.screen} "
        f"resolution={width}x{height} proxy_args={proxy_args}")

    for i, url in enumerate(urls):
        window = {
            'url': url,
            'x': x_offset + i * tile_width,
            'y': y_offset,
            'width': tile_width,
            'height': height,
            'fullscreen': len(urls) == 1,
            'profile_dir': f"{PROFILE_BASE}-{i}",
        }
        launch_window(binary, window, proxy_args)


if __name__ == '__main__':
    main()
