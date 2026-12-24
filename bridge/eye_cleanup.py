#!/usr/bin/python3
"""Idle watchdog (cron, every minute): release Eye Florence-2 session (via Bridge localhost endpoint) and Reactor/
classifier qwen3 after ~2 min idle; defer qwen unload while classification
or Reactor chat in flight. Survives browser/tab death and Bridge restarts."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import eye, model_idle
if __name__ == "__main__":
    idle = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("EYE_IDLE_SECONDS", "120"))
    print("eye:", eye.cleanup_idle(idle))
    print("qwen:", model_idle.cleanup_qwen(idle))
