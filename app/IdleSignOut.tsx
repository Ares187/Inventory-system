"use client";

import { useEffect } from "react";

const activityKey = "feldryva:last-employee-activity";
const idleLimit = 2 * 60 * 60 * 1000;

export default function IdleSignOut() {
  useEffect(() => {
    let lastActivity = Date.now();
    let timer: number;
    let signingOut = false;
    let disposed = false;

    function readActivity() {
      try {
        return Number(localStorage.getItem(activityKey)) || lastActivity;
      } catch {
        return lastActivity;
      }
    }

    function saveActivity(time: number) {
      lastActivity = time;
      try {
        localStorage.setItem(activityKey, String(time));
      } catch {
        // Continue tracking activity in this tab.
      }
    }

    async function signOut() {
      signingOut = true;
      try {
        const response = await fetch("/api/auth/logout", {
          method: "POST",
          signal: AbortSignal.timeout(10_000),
        });
        if (!response.ok) throw new Error("Sign-out failed");
        if (!disposed) window.location.replace("/login");
      } catch {
        if (disposed) return;
        signingOut = false;
        timer = window.setTimeout(checkIdle, 5000);
      }
    }

    function checkIdle() {
      if (signingOut) return;
      window.clearTimeout(timer);
      const remaining = readActivity() + idleLimit - Date.now();
      if (remaining <= 0) {
        void signOut();
      } else {
        timer = window.setTimeout(checkIdle, remaining);
      }
    }

    function onActivity() {
      if (signingOut) return;
      const now = Date.now();
      if (now - readActivity() < idleLimit) saveActivity(now);
      checkIdle();
    }

    function onStorage(event: StorageEvent) {
      if (event.key === activityKey) checkIdle();
    }

    saveActivity(readActivity());
    checkIdle();
    const events = ["pointerdown", "keydown", "wheel"];
    for (const event of events) {
      window.addEventListener(event, onActivity, { passive: true });
    }
    window.addEventListener("focus", checkIdle);
    window.addEventListener("pageshow", checkIdle);
    window.addEventListener("storage", onStorage);
    document.addEventListener("visibilitychange", checkIdle);

    return () => {
      disposed = true;
      window.clearTimeout(timer);
      for (const event of events) window.removeEventListener(event, onActivity);
      window.removeEventListener("focus", checkIdle);
      window.removeEventListener("pageshow", checkIdle);
      window.removeEventListener("storage", onStorage);
      document.removeEventListener("visibilitychange", checkIdle);
    };
  }, []);

  return null;
}
