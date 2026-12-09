"""Start or reuse the shared developer gateway without copying its key to either app."""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
GATEWAY = "http://127.0.0.1:8765"


def gateway_status():
    try:
        with urllib.request.urlopen(GATEWAY + "/v1/status", timeout=2) as response:
            status = json.load(response)
    except urllib.error.URLError:
        return None
    except (OSError, ValueError) as error:
        raise SystemExit("Port 8765 did not return the OpenNotes status document.") from error
    if status.get("agent_model") != "gpt-6-luna" or "configured" not in status:
        raise SystemExit("Another service is using port 8765. Stop it or start OpenNotes manually on a different port.")
    return status


def start_gateway():
    status = gateway_status()
    if status is not None:
        return status
    log_dir = Path.home()/"Library/Logs/OpenNotes"
    log_dir.mkdir(parents=True,exist_ok=True)
    log_path = log_dir/"gateway.log"
    fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    local_python = ROOT/"Server/.venv/bin/python"
    python = str(local_python) if local_python.is_file() else sys.executable
    with os.fdopen(fd,"ab") as log:
        proc = subprocess.Popen([python,"-m","opennotes_server"],cwd=ROOT/"Server",stdout=log,stderr=log,
                                stdin=subprocess.DEVNULL,start_new_session=True)
    for _ in range(30):
        if proc.poll() is not None:
            raise SystemExit(f"Gateway exited at startup. See {log_path}")
        status = gateway_status()
        if status is not None: return status
        time.sleep(.2)
    raise SystemExit(f"Gateway startup timed out. See {log_path}")
