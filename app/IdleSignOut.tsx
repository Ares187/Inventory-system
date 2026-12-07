"use client";

import { useEffect } from "react";
import { employeeLoginPath } from "../lib/employee-login-path";

const activityKey = "feldryva:last-employee-activity";
const idleLimit = 2 * 60 * 60 * 1000;

export default function IdleSignOut() {
  useEffect(() => {
    let lastActivity = Date.now();
    let timer: number;
    let signingOut = false;
    let disposed = false;
    let checkingSession = false;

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

    function goToLogin() {
      window.location.replace(employeeLoginPath(window.location.pathname));
    }

    async function signOut() {
      signingOut = true;
      try {
        const response = await fetch("/api/auth/logout", {
          method: "POST",
          signal: AbortSignal.timeout(10_000),
        });
        if (!response.ok) throw new Error("Sign-out failed");
        if (!disposed) goToLogin();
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

    async function onResume() {
      if (document.visibilityState !== "visible") return;
      checkIdle();
      if (signingOut || checkingSession) return;

      checkingSession = true;
      try {
        const response = await fetch("/api/auth/me", {
          cache: "no-store",
          signal: AbortSignal.timeout(10_000),
        });
        if (response.status === 401 && !disposed && !signingOut) goToLogin();
      } catch {
        // A network failure during wake-up does not mean the session expired.
      } finally {
        checkingSession = false;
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
    window.addEventListener("focus", onResume);
    window.addEventListener("pageshow", onResume);
    window.addEventListener("storage", onStorage);
    document.addEventListener("visibilitychange", onResume);

    return () => {
      disposed = true;
      window.clearTimeout(timer);
      for (const event of events) window.removeEventListener(event, onActivity);
      window.removeEventListener("focus", onResume);
      window.removeEventListener("pageshow", onResume);
      window.removeEventListener("storage", onStorage);
      document.removeEventListener("visibilitychange", onResume);
    };
  }, []);

  return null;
}
