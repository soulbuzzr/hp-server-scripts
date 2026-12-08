#!/usr/bin/env python3
"""Automate a dry-run check or reboot of a PPC/Excitel XPON ONU.

Project layout expected:
    Router/
      env/excitel_router.conf
      maintenance/router_reboot_excitel.py
      .venv/

Default operation is SAFE DRY-RUN: log in, locate the known firmware reboot
form, then log out. Pass --execute to click the reboot control once.

The script loads env/excitel_router.conf itself (without requiring `source`).
Systemd may also load the same file through its EnvironmentFile directive.
"""
from __future__ import annotations

import argparse
import logging
import os
import re
import sys
import time
from pathlib import Path
from urllib.parse import urlparse

from playwright.sync_api import (
    Browser,
    Locator,
    Page,
    TimeoutError as PlaywrightTimeoutError,
    sync_playwright,
)


# Resolve paths relative to this script, not the shell's current directory.
PROJECT_DIR = Path(__file__).resolve().parents[1]
ENV_FILE = PROJECT_DIR / "env" / "excitel_router.conf"
LOG = logging.getLogger("router_reboot")


def load_env_file(path: Path) -> None:
    """Load simple KEY=VALUE settings; existing process variables win."""
    if not path.is_file():
        LOG.warning("Configuration file not found: %s", path)
        return

    for line_number, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].lstrip()
        key, separator, value = line.partition("=")
        key = key.strip()
        if not separator or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key):
            LOG.warning("Ignoring malformed configuration line %s in %s", line_number, path)
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1]
        os.environ.setdefault(key, value)


load_env_file(ENV_FILE)

ROUTER_URL = os.getenv("ROUTER_URL", "http://192.168.0.1").rstrip("/")
ROUTER_USERNAME = os.getenv("ROUTER_USERNAME", "admin")
ROUTER_PASSWORD = os.getenv("ROUTER_PASSWORD", "admin")
ARTIFACT_DIR = Path(
    os.path.expanduser(
        os.getenv("ROUTER_REBOOT_ARTIFACT_DIR", str(Path.home() / "router-reboot-debug"))
    )
)
LOGIN_PATH = os.getenv("ROUTER_LOGIN_PATH", "/admin/login.asp")

REBOOT_FORM_SELECTOR = 'form#reboot[action*="/boaform/admin/formReboot"]'
REBOOT_TEXT = re.compile(r"^\s*reboot\s*$", re.IGNORECASE)
LOGOUT_TEXT = re.compile(r"^\s*logout\s*$", re.IGNORECASE)


def is_visible(locator: Locator) -> bool:
    try:
        return locator.count() > 0 and locator.first.is_visible()
    except Exception:
        return False


def first_visible(page: Page, selectors: tuple[str, ...]) -> Locator | None:
    for selector in selectors:
        candidate = page.locator(selector)
        if is_visible(candidate):
            return candidate.first
    return None


def save_debug(page: Page, label: str) -> None:
    """Save useful evidence only on errors; never save passwords explicitly."""
    try:
        ARTIFACT_DIR.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        LOG.warning("Cannot create debug directory %s: %s", ARTIFACT_DIR, exc)
        return

    try:
        page.screenshot(path=str(ARTIFACT_DIR / f"{label}.png"), full_page=True)
    except Exception as exc:
        LOG.warning("Could not save diagnostic screenshot: %s", exc)

    try:
        (ARTIFACT_DIR / f"{label}.html").write_text(page.content(), encoding="utf-8")
    except Exception as exc:
        LOG.warning("Could not save diagnostic HTML: %s", exc)

    try:
        frame_lines = [f"{index}: {frame.url}" for index, frame in enumerate(page.frames)]
        (ARTIFACT_DIR / f"{label}-frames.txt").write_text(
            "\n".join(frame_lines) + "\n", encoding="utf-8"
        )
    except Exception:
        pass

    LOG.info("Diagnostic files, if saved, are in %s", ARTIFACT_DIR)


def wait_for_page(page: Page, delay_ms: int = 800) -> None:
    try:
        page.wait_for_load_state("domcontentloaded", timeout=5_000)
    except PlaywrightTimeoutError:
        # Some router pages update their iframe without a full page navigation.
        pass
    page.wait_for_timeout(delay_ms)


def make_dialog_handler():
    """Accept only recognizable reboot/logout confirmation dialogs."""
    def handle_dialog(dialog) -> None:
        message = dialog.message or ""
        if re.search(r"reboot|restart|logout|log\s*out|confirm|are you sure", message, re.I):
            LOG.info("Accepting router confirmation dialog: %s", message[:180])
            dialog.accept()
        else:
            LOG.warning("Dismissing unexpected browser dialog: %s", message[:180])
            dialog.dismiss()
    return handle_dialog


def login(page: Page) -> None:
    login_url = f"{ROUTER_URL}{LOGIN_PATH}"
    LOG.info("Opening router login page: %s", login_url)
    page.goto(login_url, wait_until="domcontentloaded", timeout=25_000)
    page.wait_for_timeout(700)

    username_field = first_visible(page, (
        'input[name*="user" i]',
        'input[id*="user" i]',
        'input[placeholder*="user" i]',
        'input[type="text"]',
        'input:not([type])',
    ))
    password_field = first_visible(page, ('input[type="password"]',))

    if username_field is None or password_field is None:
        save_debug(page, "login-form-not-found")
        raise RuntimeError("Could not identify the username and password fields")

    username_field.fill(ROUTER_USERNAME)
    password_field.fill(ROUTER_PASSWORD)

    submit = first_visible(page, (
        'button[type="submit"]',
        'input[type="submit"]',
        'button:has-text("Login")',
        'button:has-text("Log in")',
    ))
    if submit is not None:
        submit.click(timeout=6_000)
    else:
        password_field.press("Enter")

    wait_for_page(page, 900)

    try:
        body_text = page.locator("body").inner_text(timeout=2_000)
    except Exception:
        body_text = ""

    if re.search(r"you have logined.*please logout", body_text, re.I | re.S):
        save_debug(page, "active-router-session")
        raise RuntimeError(
            "Router reports an existing administrator session. Log out of the previous "
            "session in the router UI or wait for its timeout, then retry."
        )

    if is_visible(page.locator('input[type="password"]')):
        save_debug(page, "login-may-have-failed")
        raise RuntimeError(
            "Login did not appear to complete. Check credentials and diagnostic files."
        )

    LOG.info("Login appears successful")


def all_frames(page: Page):
    frames = [page.main_frame]
    frames.extend(frame for frame in page.frames if frame != page.main_frame)
    return frames


def find_reboot_form(page: Page, timeout_ms: int = 15_000) -> Locator | None:
    """Find the specific reboot form observed in the router's saved HTML."""
    deadline = time.monotonic() + timeout_ms / 1000
    while time.monotonic() < deadline:
        for frame in all_frames(page):
            try:
                form = frame.locator(REBOOT_FORM_SELECTOR).first
                if not form.is_visible():
                    continue
                action = form.get_attribute("action") or ""
                text = form.inner_text(timeout=1_000)
                if "/boaform/admin/formReboot" in action and re.search(r"\breboot\b", text, re.I):
                    LOG.info("Found PPC/Excitel reboot form in frame %s", frame.url)
                    return form
            except Exception:
                # Router frames can navigate while the menu is being populated.
                continue
        page.wait_for_timeout(350)
    return None


def logout_router(page: Page) -> bool:
    """Click the firmware's visible Logout item to release its single admin session."""
    for frame in all_frames(page):
        candidates = (
            frame.get_by_text(LOGOUT_TEXT, exact=True),
            frame.locator(
                'a[href*="logout" i], button[aria-label*="logout" i], [onclick*="logout" i]'
            ),
            frame.locator('a:has-text("Logout"), button:has-text("Logout")'),
        )
        for candidate in candidates:
            try:
                if candidate.count() and candidate.first.is_visible():
                    LOG.info("Logging out of router administrator session")
                    candidate.first.click(timeout=5_000)
                    wait_for_page(page, 900)
                    LOG.info("Logout control was activated")
                    return True
            except Exception as exc:
                LOG.debug("Logout candidate failed: %s", exc)

    LOG.error("Could not locate the router Logout control; the admin session may remain active")
    save_debug(page, "logout-control-not-found")
    return False


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Log in to a PPC/Excitel XPON ONU and optionally reboot it"
    )
    parser.add_argument(
        "--execute",
        action="store_true",
        help="click the router's Reboot control once; without this flag only perform a dry run",
    )
    args = parser.parse_args()

    if not ROUTER_URL or not ROUTER_USERNAME or not ROUTER_PASSWORD:
        LOG.error("ROUTER_URL, ROUTER_USERNAME and ROUTER_PASSWORD must be configured")
        return 2

    LOG.info("Project directory: %s", PROJECT_DIR)
    LOG.info("Router URL: %s", ROUTER_URL)
    LOG.info("Mode: %s", "EXECUTE" if args.execute else "DRY RUN")

    authenticated = False
    reboot_attempted = False
    post_requests: list[str] = []

    with sync_playwright() as playwright:
        browser: Browser | None = None
        context = None
        try:
            browser = playwright.chromium.launch(headless=True)
            # A fresh, ephemeral context avoids retaining browser cookies/history/profile.
            context = browser.new_context(ignore_https_errors=True)
            page = context.new_page()
            page.set_default_timeout(6_000)
            page.on("dialog", make_dialog_handler())

            def observe_request(request) -> None:
                try:
                    parsed = urlparse(request.url)
                    if (
                        request.method.upper() == "POST"
                        and parsed.path.endswith("/boaform/admin/formReboot")
                    ):
                        post_requests.append(request.url)
                        LOG.info("Observed POST to the router reboot endpoint")
                except Exception:
                    pass

            page.on("request", observe_request)

            login(page)
            authenticated = True

            reboot_form = find_reboot_form(page)
            if reboot_form is None:
                save_debug(page, "reboot-control-not-found")
                raise RuntimeError(
                    "Could not locate form#reboot[action*='/boaform/admin/formReboot']. "
                    "Inspect the saved screenshot and HTML."
                )

            if not args.execute:
                LOG.info("DRY RUN: reboot form found; no reboot request was sent")
                return 0

            # Click the visible Reboot label inside the form. Its click bubbles to
            # the form's firmware JavaScript handler, which shows the confirmation.
            reboot_label = reboot_form.locator('p[data-i18n="REBOOT"]').first
            if not is_visible(reboot_label):
                reboot_label = reboot_form.locator("p").filter(has_text=REBOOT_TEXT).first
            if not is_visible(reboot_label):
                save_debug(page, "reboot-label-not-found")
                raise RuntimeError("Reboot form exists, but its visible Reboot label was not found")

            LOG.warning("EXECUTE mode: clicking the router Reboot control once")
            # Set this before click: if the browser times out after dispatch, do not
            # attempt logout or an automatic retry; the router may already be rebooting.
            reboot_attempted = True
            try:
                reboot_label.click(timeout=8_000)
            except Exception as exc:
                LOG.error(
                    "Reboot click outcome is uncertain: %s. Check router status before retrying; "
                    "the script will not send a second request.", exc
                )
                return 1

            page.wait_for_timeout(2_500)
            if post_requests:
                LOG.info(
                    "Router reboot POST was observed. The router may now be restarting; "
                    "allow it time to come back online."
                )
                return 0

            LOG.error(
                "The Reboot label was clicked, but no POST to /boaform/admin/formReboot "
                "was observed. The outcome is uncertain; check the router before retrying."
            )
            save_debug(page, "reboot-request-not-observed")
            return 1

        finally:
            # A reboot request drops the admin session, so do not send a logout
            # request after attempting it. For dry-runs/errors after login, log out.
            if authenticated and not reboot_attempted:
                try:
                    logout_router(page)
                except Exception as exc:
                    LOG.warning("Logout cleanup failed: %s", exc)

            if context is not None:
                try:
                    context.close()
                except Exception:
                    pass
            if browser is not None:
                try:
                    browser.close()
                except Exception:
                    pass


if __name__ == "__main__":
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
        stream=sys.stdout,
    )
    try:
        sys.exit(main())
    except Exception as exc:
        LOG.error("Router reboot failed: %s", exc)
        sys.exit(1)
