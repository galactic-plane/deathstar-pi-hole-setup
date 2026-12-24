#!/usr/bin/python3
"""Idle watchdog (cron, every minute): release Eye Florence-2 session (via Bridge localhost endpoint) and Reactor/
classifier qwen3 after ~2 min idle; defer qwen unload while classification
or Reactor chat in flight. If the Bridge is unreachable the Eye session
is left active so the next run retries (clearing it here would release
nothing in the Bridge and leak Florence). Each cleanup is isolated: an
Eye failure must not skip the qwen cleanup, or vice versa."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import eye, model_idle
if __name__ == "__main__":
    idle = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("EYE_IDLE_SECONDS", "120"))
    for name, fn in (("eye", eye.cleanup_idle),
                     ("qwen", model_idle.cleanup_qwen)):
        try:
            print(name + ":", fn(idle))
        except Exception as e:
            print(name + ":", {"ok": False, "action": "error",
                               "error": str(e)})
