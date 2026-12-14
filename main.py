#!/usr/bin/python3
"""Main server script for the AutoKiosk web panel.

Flask web interface for remote control of the kiosk Chromium browser:
open/close/reopen URLs, history, favorites and proxy settings (SQLite).

The browser itself is started via kiosk.py, which launches Chromium
windows with kiosk flags. Chromium processes are NOT direct children of
this process (Chromium daemonizes), so they are killed by the
--user-data-dir marker instead of pgrep -P.
"""

import subprocess
import time
import urllib.parse

import yaml
from flask import Flask, render_template, request
from flask_sqlalchemy import SQLAlchemy

CONFIG_PATH = "/etc/webview-server/config.yml"
KIOSK_PATH = "/usr/local/bin/kiosk"
WWW_PATH = "/webview-server/www/"
DB_PATH = "/webview-server"

# Marker used by kiosk.py for every --user-data-dir of launched windows.
BROWSER_PROFILE_MARKER = "user-data-dir=/tmp/autokiosk-profile"

PROXY_KEYS = ("proxy_server", "proxy_bypass_list", "proxy_pac_url")

app = Flask("wv-server", template_folder=WWW_PATH)
app.config['SQLALCHEMY_DATABASE_URI'] = f'sqlite:///{DB_PATH}/data.db'
db = SQLAlchemy(app)


class History(db.Model):
    """Opened URLs history."""

    id = db.Column(db.Integer, primary_key=True)
    url = db.Column(db.String(255), nullable=False)

class Favorite(db.Model):
    """Pinned URLs shown on the main page."""

    id = db.Column(db.Integer, primary_key=True)
    url = db.Column(db.String(255), nullable=False)

class Setting(db.Model):
    """Key-value settings editable from the web panel."""

    key = db.Column(db.String(64), primary_key=True)
    value = db.Column(db.String(255), nullable=False, default="")

with app.app_context():
    db.create_all()


@app.route('/', methods=['GET', 'POST'])
def index():
    """Render the panel and handle its actions."""
    if request.method == 'POST':
        action = request.form['action']
        raw_input = request.form.get('url', '').strip()

        if action == 'open' and raw_input:
            urls = parse_urls(raw_input)
            if urls:
                db.session.add(History(url=raw_input))
                db.session.commit()
                kill_browser()
                start_browser(urls)

        elif action == 'close':
            kill_browser()

        elif action == 'reopen':
            last_record = History.query.order_by(History.id.desc()).first()
            if last_record:
                kill_browser()
                start_browser(parse_urls(last_record.url))

        elif action == 'favorite':
            if raw_input and not Favorite.query.filter_by(url=raw_input).first():
                db.session.add(Favorite(url=raw_input))
                db.session.commit()

        elif action == 'del':
            favorite_record = Favorite.query.filter_by(url=raw_input).first()
            if favorite_record:
                db.session.delete(favorite_record)
                db.session.commit()

        elif action == 'save_proxy':
            save_proxy_settings()

    favorites = Favorite.query.order_by(Favorite.id.desc()).all()
    histories = History.query.order_by(History.id.desc()).limit(10).all()
    return render_template('index.html', histories=histories,
                           favorites=favorites, proxy=get_proxy_settings())


def parse_urls(raw_input):
    """Split raw user input into a list of normalized URLs.

    URLs may be separated by newlines and/or commas, like in the panel
    textarea.
    """
    urls = []
    for part in raw_input.splitlines():
        for url in part.split(','):
            url = url.strip()
            if url:
                urls.append(check_and_add_protocol(url))
    return urls


def save_proxy_settings():
    """Store proxy settings from the web panel in the database.

    Values saved here override config.yml. Clearing all fields in the
    panel disables the proxy completely.
    """
    for key in PROXY_KEYS:
        value = request.form.get(key, '').strip()
        row = Setting.query.filter_by(key=key).first()
        if row is None:
            db.session.add(Setting(key=key, value=value))
        else:
            row.value = value
    db.session.commit()


def get_proxy_settings():
    """Collect proxy settings: database overrides config.yml."""
    _, config_proxy = parse_config()
    settings = {
        'proxy_server': str(config_proxy.get('server') or ''),
        'proxy_bypass_list': str(config_proxy.get('bypass_list') or ''),
        'proxy_pac_url': str(config_proxy.get('pac_url') or ''),
    }
    for key in PROXY_KEYS:
        row = Setting.query.filter_by(key=key).first()
        if row is not None:
            settings[key] = row.value
    return settings


def browser_proxy_args(proxy):
    """Translate panel proxy settings into kiosk.py CLI arguments."""
    if proxy['proxy_pac_url']:
        return ['--proxy-pac-url', proxy['proxy_pac_url']]
    if proxy['proxy_server']:
        args = ['--proxy-server', proxy['proxy_server']]
        if proxy['proxy_bypass_list']:
            args += ['--proxy-bypass-list', proxy['proxy_bypass_list']]
        return args
    return []


def start_browser(urls):
    """Open the given URLs in kiosk-mode Chromium via kiosk.py."""
    args = ["python3", KIOSK_PATH, "--urls"] + urls
    args += browser_proxy_args(get_proxy_settings())
    try:
        print(f"Open browser windows: {urls}")
        # The launcher exits right after spawning Chromium, so there is
        # nothing to wait for here.
        subprocess.Popen(args, stdout=subprocess.DEVNULL,  # pylint: disable=consider-using-with
                         stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as e:
        print(f'Error opening browser: {e}')


def kill_browser():
    """Kill all Chromium windows launched by kiosk.py.

    Chromium daemonizes and forks away from the launcher, so there is no
    direct child PID to kill. All our windows carry the dedicated
    --user-data-dir marker, which is matched here instead. A short pause
    lets Chromium release the profiles before a relaunch.
    """
    try:
        subprocess.run(["pkill", "-f", BROWSER_PROFILE_MARKER], check=False)
        time.sleep(1)
    except (OSError, subprocess.SubprocessError) as e:
        print(f'Error killing browser: {e}')


def check_and_add_protocol(url):
    """Add https:// to the URL when no protocol is given."""
    url = urllib.parse.unquote(url)
    if not url.startswith('http://') and not url.startswith('https://'):
        url = 'https://' + url
    return url


def parse_config():
    """Read the panel config: network settings and proxy defaults."""
    try:
        with open(CONFIG_PATH, 'r', encoding="utf-8") as file:
            config = yaml.safe_load(file) or {}
        network = config.get('network') or {}
        proxy = config.get('proxy') or {}
        return network, proxy
    except (OSError, yaml.YAMLError):
        print("Config error, set default vars")
        return {}, {}


def get_listen_address():
    """Return (listen_ip, port) for the Flask server."""
    network, _ = parse_config()
    try:
        port = int(network.get('port', 80))
    except (TypeError, ValueError):
        port = 80
    address = str(network.get('listen_ip', '0.0.0.0'))
    return address, port


if __name__ == '__main__':
    listen_address, listen_port = get_listen_address()
    app.run(host=listen_address, port=listen_port, debug=False)
