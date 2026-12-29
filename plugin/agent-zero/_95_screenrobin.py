"""Agent Zero user extension for tool_execute_before. No chat pause state changes."""

import asyncio
import fcntl
import os
import re

from helpers.extension import Extension


_LOCK = "/a0/usr/plugins/_desktop/sessions/.screenrobin.lock"
_DESKTOP = re.compile(
    r"\b(?:desktopctl(?:\.sh)?|xdotool|ydotool|wmctrl|pyautogui|pynput|XTestFake\w+|"
    r"xte|xdo|xclip|xsel)\b|\bDISPLAY\s*=|\$\{?DESKTOP\b",
    re.IGNORECASE,
)


def _controlled():
    try:
        fd = os.open(_LOCK, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


class ScreenRobin(Extension):
    async def execute(self, tool_name="", tool_args=None, **kwargs):
        if tool_name != "code_execution_tool":
            return
        code = (tool_args or {}).get("code")
        if not isinstance(code, str) or not _DESKTOP.search(code):
            return
        while _controlled():
            await asyncio.sleep(0.2)
            if self.agent is not None:
                await self.agent.handle_intervention()
